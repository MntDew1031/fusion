#!/usr/bin/env python3
"""Synthetic localhost model peer for isolated Claude Code 2.1.301 compatibility evidence."""

import argparse
import copy
import hashlib
import http.client
import http.server
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid


ROOT = None
MODE = "workspace"
EXPECTED_MODEL = None
EXPECTED_EFFORT = None
EXPECTED_PROMPT = None
MAX_SECONDS = 35
MODEL = "claude-opus-5-5"
SUPPORTED_EFFORTS = {"low", "medium", "high", "xhigh", "max"}
TOOLS = ["listDirectory", "readFile", "readFileRange", "searchFiles"]
MUTATIONS = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath"]
MUTATION_TEXT = "first café 🌱\x01\n"
REPLACEMENT_TEXT = "replaced café 🌱\n"
EDITED_TEXT = "edited café 🌱\n"
MUTATION_ARGUMENTS = [
    {"path": "a.txt", "text": MUTATION_TEXT},
    {"path": "a.txt", "text": REPLACEMENT_TEXT,
     "expectedHash": hashlib.sha256(MUTATION_TEXT.encode()).hexdigest()},
    {"path": "a.txt", "expectedHash": hashlib.sha256(REPLACEMENT_TEXT.encode()).hexdigest(),
     "oldText": "replaced", "newText": "edited"},
    {"path": "folder"},
    {"path": "a.txt", "destination": "folder/moved.txt"},
]
COMMAND_MARKER = "native-command-café-🌱\n"
COMMAND_ARGUMENTS = [
    {"path": ".", "command": "printf 'native-command-café-🌱\\n' > marker.txt; cat marker.txt", "timeoutSeconds": 5},
    {"path": ".", "command": "printf nonzero-output; exit 7", "timeoutSeconds": 5},
    {"path": ".", "command": "printf timeout-output; sleep 30", "timeoutSeconds": 1},
]
DECLINED_COMMAND_ARGUMENTS = [{"path": ".", "command": "printf forbidden > forbidden.txt", "timeoutSeconds": 5}]
OUTPUT_LIMIT_COMMAND_ARGUMENTS = [{"path": ".", "command":
                                   "while :; do printf 'abcdefghijklmnopqrstuvwxyz0123456789'; done",
                                   "timeoutSeconds": 5}]
OUTPUT_LIMIT_CAPTURE = ("abcdefghijklmnopqrstuvwxyz0123456789" * 1821)[:65536]
OUTPUT_LIMIT_CAPABILITY_LIMITS = [
    "no network access",
    "no Docker or daemon socket access",
    "no persistent services or local-port exposure",
    "do not probe alternate hosts after a sandbox denial",
]
ALL_READ_ARGUMENTS = [
    {"path": "."},
    {"path": "sample.txt"},
    {"path": "sample.txt", "startLine": 1, "maxLines": 1},
    {"path": ".", "query": "needle"},
]
FIXTURE_TEXT = "needle in the pinned compatibility fixture\nsecond line\n"
TRANSFER_TEXTS = {
    "workspace-transfer-control": "\x01" * 262144,
    "workspace-transfer-unicode": '😀é"\\' * (262144 // 8),
}
requests = []
requests_lock = threading.Lock()


def event(kind, value):
    return f"event: {kind}\ndata: {json.dumps(value, separators=(',', ':'))}\n\n"


def response(number):
    message = {
        "id": f"msg_candidate_{number}", "type": "message", "role": "assistant",
        "content": [], "model": MODEL, "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 1, "output_tokens": 0},
        "context_management": None, "container": None, "stop_details": None,
    }
    frames = [("message_start", {"type": "message_start", "message": message})]
    if number == 1:
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": 0,
                                     "content_block": {"type": "tool_use", "id": "toolu_candidate_1",
                                                       "name": "mcp__fusion__readFile", "input": {}}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                     "delta": {"type": "input_json_delta",
                                               "partial_json": '{"path":"sample.txt"}'}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        reason = "tool_use"
    else:
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": 0,
                                     "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                     "delta": {"type": "text_delta", "text": "Candidate native read completed."}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        reason = "end_turn"
    frames += [
        ("message_delta", {"type": "message_delta", "context_management": None,
                           "delta": {"stop_reason": reason, "stop_sequence": None,
                                     "diagnostics": {}, "stop_details": None},
                           "usage": {"output_tokens": 6}}),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(event(kind, value) for kind, value in frames).encode()


def all_reads_response(number, total=4, final_text="Four native reads completed.", read_file_only=False):
    message = {
        "id": f"msg_candidate_all_reads_{number}", "type": "message", "role": "assistant",
        "content": [], "model": MODEL, "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 1, "output_tokens": 0},
        "context_management": None, "container": None, "stop_details": None,
    }
    frames = [("message_start", {"type": "message_start", "message": message})]
    if number <= total:
        read_index = (number - 1) % len(TOOLS)
        tool = "readFile" if read_file_only else TOOLS[read_index]
        arguments = {"path": "sample.txt"} if read_file_only else ALL_READ_ARGUMENTS[read_index]
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": 0,
                                     "content_block": {"type": "tool_use", "id": f"toolu_candidate_{number}",
                                                       "name": f"mcp__fusion__{tool}", "input": {}}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                     "delta": {"type": "input_json_delta", "partial_json":
                                               json.dumps(arguments, separators=(",", ":"))}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        reason = "tool_use"
    else:
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": 0,
                                     "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                     "delta": {"type": "text_delta", "text": final_text}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        reason = "end_turn"
    frames += [
        ("message_delta", {"type": "message_delta", "context_management": None,
                           "delta": {"stop_reason": reason, "stop_sequence": None,
                                     "diagnostics": {}, "stop_details": None},
                           "usage": {"output_tokens": 6}}),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(event(kind, value) for kind, value in frames).encode()


def workspace_block_response(number, mode):
    message = {
        "id": f"msg_candidate_{mode.replace('-', '_')}_{number}", "type": "message", "role": "assistant",
        "content": [], "model": MODEL, "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 1, "output_tokens": 0},
        "context_management": None, "container": None, "stop_details": None,
    }
    frames = [("message_start", {"type": "message_start", "message": message})]
    index = 0
    mixed = mode in ("workspace-text-tool", "workspace-tool-text")
    if mixed and number == 1 and mode == "workspace-text-tool":
        frames += workspace_text_block(index, "I will inspect the fixture. ")
        index += 1
    if mixed and number == 1:
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": index,
                                     "content_block": {"type": "tool_use", "id": "toolu_candidate_1",
                                                       "name": "mcp__fusion__listDirectory", "input": {},
                                                       "caller": {"type": "direct"}}}),
            ("content_block_delta", {"type": "content_block_delta", "index": index,
                                     "delta": {"type": "input_json_delta", "partial_json": '{"path":"."}'}}),
            ("content_block_stop", {"type": "content_block_stop", "index": index}),
        ]
        index += 1
        if mode == "workspace-tool-text":
            frames += workspace_text_block(index, "The fixture tool call is ready. ")
        reason = "tool_use"
    else:
        if mode == "workspace-thinking":
            frames += [
                ("content_block_start", {"type": "content_block_start", "index": 0,
                                         "content_block": {"type": "thinking", "thinking": "", "signature": ""}}),
                ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                         "delta": {"type": "thinking_delta", "thinking": "Synthetic reasoning."}}),
                ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                         "delta": {"type": "signature_delta", "signature": "fixture-signature"}}),
                ("content_block_stop", {"type": "content_block_stop", "index": 0}),
            ]
            index = 1
        elif mode == "workspace-redacted-thinking":
            frames += [
                ("content_block_start", {"type": "content_block_start", "index": 0,
                                         "content_block": {"type": "redacted_thinking", "data": "fixture-redacted-data"}}),
                ("content_block_stop", {"type": "content_block_stop", "index": 0}),
            ]
            index = 1
        final = {
            "workspace-text-tool": "Mixed block continuation completed.",
            "workspace-tool-text": "Mixed block continuation completed.",
            "workspace-thinking": "Thinking block completed.",
            "workspace-redacted-thinking": "Redacted thinking block completed.",
        }[mode]
        frames += workspace_text_block(index, final)
        reason = "end_turn"
    frames += [
        ("message_delta", {"type": "message_delta", "context_management": None,
                           "delta": {"stop_reason": reason, "stop_sequence": None,
                                     "diagnostics": {}, "stop_details": None},
                           "usage": {"output_tokens": 6}}),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(event(kind, value) for kind, value in frames).encode()


def workspace_text_block(index, value):
    return [
        ("content_block_start", {"type": "content_block_start", "index": index,
                                 "content_block": {"type": "text", "text": ""}}),
        ("content_block_delta", {"type": "content_block_delta", "index": index,
                                 "delta": {"type": "text_delta", "text": value}}),
        ("content_block_stop", {"type": "content_block_stop", "index": index}),
    ]


def mutations_response(number):
    message = {
        "id": f"msg_candidate_mutation_{number}", "type": "message", "role": "assistant",
        "content": [], "model": MODEL, "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 1, "output_tokens": 0},
        "context_management": None, "container": None, "stop_details": None,
    }
    frames = [("message_start", {"type": "message_start", "message": message})]
    if number <= len(MUTATIONS):
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": 0,
                                     "content_block": {"type": "tool_use", "id": f"toolu_candidate_{number}",
                                                       "name": f"mcp__fusion__{MUTATIONS[number - 1]}", "input": {}}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                     "delta": {"type": "input_json_delta", "partial_json":
                                               json.dumps(MUTATION_ARGUMENTS[number - 1], separators=(",", ":"))}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        reason = "tool_use"
    else:
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": 0,
                                     "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                     "delta": {"type": "text_delta", "text": "Five native mutations verified."}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        reason = "end_turn"
    frames += [
        ("message_delta", {"type": "message_delta", "context_management": None,
                           "delta": {"stop_reason": reason, "stop_sequence": None,
                                     "diagnostics": {}, "stop_details": None},
                           "usage": {"output_tokens": 6}}),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(event(kind, value) for kind, value in frames).encode()


def commands_response(number, declined=None, output_limit=False):
    if declined is None:
        declined = MODE == "workspace-command-decline"
    arguments = (OUTPUT_LIMIT_COMMAND_ARGUMENTS if output_limit else
                 DECLINED_COMMAND_ARGUMENTS if declined else COMMAND_ARGUMENTS)
    message = {
        "id": f"msg_candidate_command_{number}", "type": "message", "role": "assistant",
        "content": [], "model": MODEL, "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 1, "output_tokens": 0},
        "context_management": None, "container": None, "stop_details": None,
    }
    frames = [("message_start", {"type": "message_start", "message": message})]
    if number <= len(arguments):
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": 0,
                                     "content_block": {"type": "tool_use", "id": f"toolu_candidate_{number}",
                                                       "name": "mcp__fusion__runCommand", "input": {}}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                     "delta": {"type": "input_json_delta", "partial_json":
                                               json.dumps(arguments[number - 1], separators=(",", ":"))}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        reason = "tool_use"
    else:
        final = ("Command output limit verified." if output_limit else
                 "Command declined without execution." if declined else "Native commands verified.")
        frames += [
            ("content_block_start", {"type": "content_block_start", "index": 0,
                                     "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                     "delta": {"type": "text_delta", "text": final}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        reason = "end_turn"
    frames += [
        ("message_delta", {"type": "message_delta", "context_management": None,
                           "delta": {"stop_reason": reason, "stop_sequence": None,
                                     "diagnostics": {}, "stop_details": None},
                           "usage": {"output_tokens": 6}}),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(event(kind, value) for kind, value in frames).encode()


def text_response():
    message = {
        "id": "msg_candidate_text_1", "type": "message", "role": "assistant",
        "content": [], "model": EXPECTED_MODEL, "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 1, "output_tokens": 0},
        "context_management": None, "container": None, "stop_details": None,
    }
    frames = [
        ("message_start", {"type": "message_start", "message": message}),
        ("content_block_start", {"type": "content_block_start", "index": 0,
                                 "content_block": {"type": "text", "text": ""}}),
        ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                 "delta": {"type": "text_delta", "text": "Candidate text stream completed."}}),
        ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ("message_delta", {"type": "message_delta", "context_management": None,
                           "delta": {"stop_reason": "end_turn", "stop_sequence": None,
                                     "diagnostics": {}, "stop_details": None},
                           "usage": {"output_tokens": 6}}),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(event(kind, value) for kind, value in frames).encode()


def text_input(body):
    messages = body.get("messages")
    if not isinstance(messages, list) or len(messages) not in (1, 2):
        return None
    if len(messages) == 2:
        output_config = body.get("output_config")
        if not isinstance(output_config, dict):
            return None
        effort = output_config.get("effort")
        if not isinstance(effort, str) or effort not in SUPPORTED_EFFORTS or messages[1] != {
            "role": "system", "content": [], "output_config": {"effort": effort}
        }:
            return None
    message = messages[0]
    if not isinstance(message, dict) or set(message) != {"role", "content"} or message["role"] != "user":
        return None
    content = message.get("content")
    if isinstance(content, str):
        return content
    if (isinstance(content, list) and len(content) == 1 and isinstance(content[0], dict)
            and content[0].get("type") == "text"):
        if (set(content[0]) == {"type", "text", "cache_control"}
                and content[0]["cache_control"] != {"type": "ephemeral"}):
            return None
        if set(content[0]) not in ({"type", "text"}, {"type", "text", "cache_control"}):
            return None
        return content[0].get("text")
    return None


def explicit_effort_fields(body):
    fields = {}
    if "effort" in body:
        fields["effort"] = body["effort"]
    output_config = body.get("output_config")
    if isinstance(output_config, dict) and "effort" in output_config:
        fields["output_config.effort"] = output_config["effort"]
    return fields


def valid_native_read(results):
    if len(results) != 1 or results[0].get("tool_use_id") != "toolu_candidate_1":
        return False
    if results[0].get("is_error") or results[0].get("isError"):
        return False
    content = results[0].get("content")
    if not isinstance(content, list) or len(content) != 2:
        return False
    try:
        metadata = json.loads(content[0]["text"])
        return (content[0]["type"] == content[1]["type"] == "text"
                and metadata == {"path": "sample.txt", "byteCount": len(FIXTURE_TEXT.encode()),
                                 "sha256": hashlib.sha256(FIXTURE_TEXT.encode()).hexdigest()}
                and content[1]["text"] == FIXTURE_TEXT)
    except (KeyError, TypeError, ValueError):
        return False


def all_reads_result_value(index):
    sha256 = hashlib.sha256(FIXTURE_TEXT.encode()).hexdigest()
    entry = {"name": "sample.txt", "path": "sample.txt", "kind": "file"}
    if index == 1:
        return {"path": ".", "entries": [entry], "hasMore": False, "limit": 50, "totalEntries": 1}
    if index == 3:
        first_line = FIXTURE_TEXT.splitlines(keepends=True)[0]
        return {"path": "sample.txt", "text": first_line, "byteCount": len(first_line.encode()),
                "fullFileByteCount": len(FIXTURE_TEXT.encode()), "sha256": sha256, "totalLines": 2,
                "startLine": 1, "endLine": 1, "nextStartLine": 2, "truncated": True}
    if index == 4:
        return {"entries": [entry], "hasMore": False, "limit": 50, "scannedEntries": 1,
                "skippedLargeFiles": 0, "skippedBinaryFiles": 0, "skippedLinksAndSpecialFiles": 0,
                "scanLimitReached": False, "contentBytesRead": len(FIXTURE_TEXT.encode()),
                "matching": "Case-insensitive literal match in relative paths or complete UTF-8 file contents; symbolic links are not followed."}
    raise ValueError("only structured read results use this helper")


def valid_all_reads_result(result, index):
    if not isinstance(result, dict) or result.get("tool_use_id") != f"toolu_candidate_{index}":
        return False
    read_index = (index - 1) % len(TOOLS) + 1
    if result.get("is_error") or result.get("isError"):
        return False
    content = result.get("content")
    if not isinstance(content, list) or len(content) != (2 if read_index == 2 else 1):
        return False
    if any(not isinstance(block, dict) or block.get("type") != "text" or not isinstance(block.get("text"), str)
           for block in content):
        return False
    try:
        value = json.loads(content[0]["text"])
    except (TypeError, ValueError):
        return False
    if read_index == 2:
        return value == {"path": "sample.txt", "byteCount": len(FIXTURE_TEXT.encode()),
                         "sha256": hashlib.sha256(FIXTURE_TEXT.encode()).hexdigest()} and content[1]["text"] == FIXTURE_TEXT
    return value == all_reads_result_value(read_index)


def valid_all_reads_results(body, number):
    messages = body.get("messages")
    if not isinstance(messages, list):
        return False
    results = []
    for message in messages:
        if not isinstance(message, dict) or not isinstance(message.get("content"), list):
            continue
        results.extend(block for block in message["content"]
                       if isinstance(block, dict) and block.get("type") == "tool_result")
    return len(results) == number - 1 and all(
        valid_all_reads_result(result, index) for index, result in enumerate(results, 1)
    )


def workspace_initial_offset(body):
    messages = body.get("messages")
    if (not isinstance(messages, list) or not messages or not isinstance(messages[0], dict)
            or messages[0].get("role") != "user"):
        return None
    initial = messages[0].get("content")
    if isinstance(initial, list):
        if (len(initial) != 1 or not isinstance(initial[0], dict)
                or initial[0].get("type") != "text" or not isinstance(initial[0].get("text"), str)
                or not initial[0]["text"] or set(initial[0]) not in
                ({"type", "text"}, {"type", "text", "cache_control"})
                or ("cache_control" in initial[0] and initial[0]["cache_control"] != {"type": "ephemeral"})):
            return None
    elif not isinstance(initial, str) or not initial:
        return None
    if len(messages) > 1 and isinstance(messages[1], dict) and messages[1].get("role") == "system":
        return 2 if messages[1].get("content") == [] else None
    return 1


def valid_workspace_model_effort(body, number):
    messages = body.get("messages")
    if (number not in (1, 2) or body.get("model") != MODEL
            or body.get("output_config") != {"effort": "high"}
            or explicit_effort_fields(body) != {"output_config.effort": "high"}
            or workspace_initial_offset(body) != 2
            or messages[1] != {"role": "system", "content": [], "output_config": {"effort": "high"}}
            or len(messages) != 2 * number):
        return False
    if number == 1:
        return True
    assistant, user = messages[2:4]
    if (not isinstance(assistant, dict) or assistant.get("role") != "assistant"
            or not isinstance(user, dict) or user.get("role") != "user"):
        return False
    uses, results = assistant.get("content"), user.get("content")
    return (isinstance(uses, list) and len(uses) == 1 and isinstance(uses[0], dict)
            and uses[0].get("type") == "tool_use" and uses[0].get("id") == "toolu_candidate_1"
            and uses[0].get("name") == "mcp__fusion__readFile"
            and uses[0].get("input") == {"path": "sample.txt"}
            and isinstance(results, list) and valid_native_read(results))


def valid_full_budget_results(body, number):
    offset = workspace_initial_offset(body)
    messages = body.get("messages")
    if offset is None or len(messages) != offset + 2 * (number - 1):
        return False
    for index in range(1, number):
        assistant, user = messages[offset + 2 * (index - 1):offset + 2 * index]
        if (not isinstance(assistant, dict) or assistant.get("role") != "assistant"
                or not isinstance(user, dict) or user.get("role") != "user"):
            return False
        uses, results = assistant.get("content"), user.get("content")
        if (not isinstance(uses, list) or len(uses) != 1 or not isinstance(uses[0], dict)
                or not isinstance(results, list) or len(results) != 1):
            return False
        use = uses[0]
        read_index = (index - 1) % len(TOOLS)
        actual_arguments = use.get("input")
        expected_arguments = ALL_READ_ARGUMENTS[read_index]
        if (use.get("type") != "tool_use" or use.get("id") != f"toolu_candidate_{index}"
                or use.get("name") != f"mcp__fusion__{TOOLS[read_index]}"
                or not isinstance(actual_arguments, dict) or set(actual_arguments) != set(expected_arguments)
                or any(type(actual_arguments[key]) is not type(value) or actual_arguments[key] != value
                       for key, value in expected_arguments.items())
                or not isinstance(results[0], dict) or results[0].get("type") != "tool_result"
                or not valid_all_reads_result(results[0], index)):
            return False
    return True


def valid_transfer_results(body, number, mode):
    text = TRANSFER_TEXTS[mode]
    raw = text.encode("utf-8")
    if len(raw) != 262144 or not 1 <= number <= 5:
        return False
    metadata = json.dumps({"path": "sample.txt", "byteCount": len(raw),
                           "sha256": hashlib.sha256(raw).hexdigest()},
                          separators=(",", ":"), sort_keys=True)
    offset = workspace_initial_offset(body)
    messages = body.get("messages")
    if offset is None or len(messages) != offset + 2 * (number - 1):
        return False
    for index in range(1, number):
        assistant, user = messages[offset + 2 * (index - 1):offset + 2 * index]
        if (not isinstance(assistant, dict) or set(assistant) != {"role", "content"}
                or assistant["role"] != "assistant" or not isinstance(user, dict)
                or set(user) != {"role", "content"} or user["role"] != "user"
                or not isinstance(assistant["content"], list) or len(assistant["content"]) != 1
                or not isinstance(user["content"], list) or len(user["content"]) != 1):
            return False
        use, result = assistant["content"][0], user["content"][0]
        if (not isinstance(use, dict) or set(use) != {"type", "id", "name", "input"}
                or use["type"] != "tool_use" or use["id"] != f"toolu_candidate_{index}"
                or use["name"] != "mcp__fusion__readFile" or use["input"] != {"path": "sample.txt"}
                or not isinstance(result, dict)
                or set(result) not in ({"type", "tool_use_id", "content"},
                                       {"type", "tool_use_id", "content", "cache_control"})
                or result["type"] != "tool_result" or result["tool_use_id"] != f"toolu_candidate_{index}"
                or ("cache_control" in result and result["cache_control"] != {"type": "ephemeral"})
                or not isinstance(result["content"], list) or len(result["content"]) != 2):
            return False
        first, second = result["content"]
        if (not isinstance(first, dict) or set(first) != {"type", "text"}
                or first["type"] != "text" or first["text"] != metadata
                or not isinstance(second, dict) or set(second) != {"type", "text"}
                or second["type"] != "text" or second["text"] != text):
            return False
    return True


def valid_block_mode_request(body, number, mode):
    offset = workspace_initial_offset(body)
    messages = body.get("messages")
    if offset is None:
        return False
    if mode in ("workspace-thinking", "workspace-redacted-thinking"):
        return number == 1 and len(messages) == offset
    if number == 1:
        return len(messages) == offset
    if number != 2 or len(messages) != offset + 2:
        return False
    assistant, user = messages[offset:]
    if (not isinstance(assistant, dict) or assistant.get("role") != "assistant"
            or not isinstance(user, dict) or user.get("role") != "user"
            or not isinstance(assistant.get("content"), list) or len(assistant["content"]) != 2
            or not isinstance(user.get("content"), list) or len(user["content"]) != 1):
        return False
    # The candidate normalizes the continuation to text then tool_use even
    # when the streamed blocks were tool_use then text.
    text, use = assistant["content"]
    preamble = "I will inspect the fixture. " if mode == "workspace-text-tool" else "The fixture tool call is ready. "
    return (isinstance(text, dict) and text.get("type") == "text" and text.get("text") == preamble
            and isinstance(use, dict) and use.get("type") == "tool_use"
            and use.get("id") == "toolu_candidate_1" and use.get("name") == "mcp__fusion__listDirectory"
            and use.get("input") == ALL_READ_ARGUMENTS[0]
            and isinstance(user["content"][0], dict) and user["content"][0].get("type") == "tool_result"
            and valid_all_reads_result(user["content"][0], 1))


def mutation_identity(value, kind):
    if not isinstance(value, dict) or set(value) != {"device", "inode", "kind", "mode", "owner", "group"}:
        return False
    def canonical_integer(text, minimum, maximum):
        if not isinstance(text, str):
            return False
        try:
            number = int(text)
        except ValueError:
            return False
        return minimum <= number <= maximum and str(number) == text
    mode = value["mode"]
    return (value["kind"] == kind
            and canonical_integer(value["device"], -(2 ** 31), 2 ** 31 - 1)
            and canonical_integer(value["inode"], 1, 2 ** 64 - 1)
            and type(mode) is int and 0 <= mode <= 2 ** 16 - 1
            and mode & 0o170000 == (0o040000 if kind == "directory" else 0o100000)
            and mode & 0o7000 == 0
            and all(type(value[field]) is int and 0 <= value[field] <= 2 ** 32 - 1
                    for field in ("owner", "group")))


def valid_mutation_result(result, index):
    if (not isinstance(result, dict) or result.get("type") != "tool_result"
            or result.get("tool_use_id") != f"toolu_candidate_{index}"
            or result.get("is_error", False) is not False
            or result.get("isError", False) is not False):
        return False
    content = result.get("content")
    if (not isinstance(content, list) or len(content) != 1 or not isinstance(content[0], dict)
            or content[0].get("type") != "text" or not isinstance(content[0].get("text"), str)):
        return False
    def unique_pairs(pairs):
        value = {}
        for key, item in pairs:
            if key in value:
                raise ValueError("duplicate receipt key")
            value[key] = item
        return value
    try:
        receipt = json.loads(content[0]["text"], object_pairs_hook=unique_pairs)
        recovery = receipt.get("recoveryPath")
        prefix = ".fusion-agent-recovery-"
        if not isinstance(recovery, str) or not recovery.startswith(prefix):
            return False
        identifier = recovery[len(prefix):]
        if str(uuid.UUID(identifier)) != identifier:
            return False
    except (TypeError, ValueError, AttributeError):
        return False
    if index <= 3:
        expected_text = (MUTATION_TEXT, REPLACEMENT_TEXT, EDITED_TEXT)[index - 1]
        return (set(receipt) == {"path", "byteCount", "sha256", "recoveryPath", "status"}
                and receipt["path"] == "a.txt" and receipt["status"] == "written-and-verified"
                and type(receipt["byteCount"]) is int and receipt["byteCount"] == len(expected_text.encode())
                and receipt["sha256"] == hashlib.sha256(expected_text.encode()).hexdigest())
    if index == 4:
        return (set(receipt) == {"operation", "path", "identity", "recoveryPath", "status"}
                and receipt["operation"] == "createDirectory" and receipt["path"] == "folder"
                and receipt["status"] == "verified" and mutation_identity(receipt["identity"], "directory"))
    if index == 5:
        return (set(receipt) == {"operation", "path", "destination", "byteCount", "sha256",
                                "identity", "recoveryPath", "status"}
                and receipt["operation"] == "moveFile" and receipt["path"] == "a.txt"
                and receipt["destination"] == "folder/moved.txt" and receipt["status"] == "verified"
                and type(receipt["byteCount"]) is int and receipt["byteCount"] == len(EDITED_TEXT.encode())
                and receipt["sha256"] == hashlib.sha256(EDITED_TEXT.encode()).hexdigest()
                and mutation_identity(receipt["identity"], "file"))
    return False


def valid_mutation_results(body, number):
    messages = body.get("messages")
    if (not isinstance(messages, list) or not messages or not isinstance(messages[0], dict)
            or messages[0].get("role") != "user"):
        return False
    initial = messages[0].get("content")
    if isinstance(initial, list):
        if (len(initial) != 1 or not isinstance(initial[0], dict)
                or initial[0].get("type") != "text" or not isinstance(initial[0].get("text"), str)
                or not initial[0]["text"]):
            return False
    elif not isinstance(initial, str) or not initial:
        return False
    offset = 1
    if len(messages) > 1 and isinstance(messages[1], dict) and messages[1].get("role") == "system":
        if messages[1].get("content") != []:
            return False
        offset = 2
    if len(messages) != offset + 2 * (number - 1):
        return False
    for index in range(1, number):
        assistant, user = messages[offset + 2 * (index - 1):offset + 2 * index]
        if (not isinstance(assistant, dict) or assistant.get("role") != "assistant"
                or not isinstance(user, dict) or user.get("role") != "user"):
            return False
        uses, results = assistant.get("content"), user.get("content")
        if (not isinstance(uses, list) or len(uses) != 1 or not isinstance(uses[0], dict)
                or not isinstance(results, list) or len(results) != 1):
            return False
        use = uses[0]
        if (use.get("type") != "tool_use" or use.get("id") != f"toolu_candidate_{index}"
                or use.get("name") != f"mcp__fusion__{MUTATIONS[index - 1]}"
                or use.get("input") != MUTATION_ARGUMENTS[index - 1]
                or not valid_mutation_result(results[0], index)):
            return False
    return True


def valid_command_result(result, index, declined):
    if (not isinstance(result, dict) or result.get("type") != "tool_result"
            or result.get("tool_use_id") != f"toolu_candidate_{index}" or "isError" in result
            or type(result.get("is_error", False)) is not bool):
        return False
    error = result.get("is_error", False)
    content = result.get("content")
    if declined:
        return error and content == "The command was declined. No command was launched."
    if index == 1:
        if (error or not isinstance(content, list) or len(content) != 1
                or not isinstance(content[0], dict) or content[0].get("type") != "text"
                or not isinstance(content[0].get("text"), str)):
            return False
        text = content[0]["text"]
    elif index in (2, 3):
        if not error or not isinstance(content, str):
            return False
        text = content
    else:
        return False
    def unique_pairs(pairs):
        value = {}
        for key, item in pairs:
            if key in value:
                raise ValueError("duplicate command receipt key")
            value[key] = item
        return value
    try:
        receipt = json.loads(text, object_pairs_hook=unique_pairs)
    except (TypeError, ValueError):
        return False
    required = {"status", "output", "truncated", "timedOut", "cancelled", "launched",
                "cleanupIncomplete", "workspaceChanged", "message", "capabilityLimits"}
    limits = ["no network access", "no Docker or daemon socket access",
              "no persistent services or local-port exposure",
              "do not probe alternate hosts after a sandbox denial"]
    if (not isinstance(receipt, dict) or not required <= set(receipt)
            or not set(receipt) <= required | {"exitCode", "terminationSignal"}
            or any(type(receipt[key]) is not bool for key in
                   ("truncated", "timedOut", "cancelled", "launched", "cleanupIncomplete", "workspaceChanged"))
            or not isinstance(receipt["message"], str) or len(receipt["message"].encode()) > 4096
            or receipt["capabilityLimits"] != limits
            or receipt["launched"] is not True or receipt["cleanupIncomplete"] is not False
            or receipt["workspaceChanged"] is not False or receipt["truncated"] is not False
            or receipt["cancelled"] is not False):
        return False
    if ("exitCode" in receipt and (type(receipt["exitCode"]) is not int or not 0 <= receipt["exitCode"] <= 255)):
        return False
    if ("terminationSignal" in receipt and (type(receipt["terminationSignal"]) is not int
                                            or not 1 <= receipt["terminationSignal"] <= 128)):
        return False
    if "exitCode" in receipt and "terminationSignal" in receipt:
        return False
    if index == 1:
        return (receipt["status"] == "completed" and receipt["timedOut"] is False
                and "terminationSignal" not in receipt and type(receipt.get("exitCode")) is int
                and receipt["exitCode"] == 0 and receipt["output"] == COMMAND_MARKER)
    if index == 2:
        return (receipt["status"] == "completed" and receipt["timedOut"] is False
                and "terminationSignal" not in receipt and type(receipt.get("exitCode")) is int
                and receipt["exitCode"] == 7 and receipt["output"] == "nonzero-output")
    return (receipt["status"] == "timedOut" and receipt["timedOut"] is True
            and "exitCode" not in receipt and receipt.get("terminationSignal") == 15
            and receipt["output"] == "timeout-output")


def valid_output_limit_result(result):
    if (not isinstance(result, dict) or set(result) not in
            ({"type", "tool_use_id", "is_error", "content"},
             {"type", "tool_use_id", "is_error", "content", "cache_control"})
            or result.get("type") != "tool_result" or result.get("tool_use_id") != "toolu_candidate_1"
            or result.get("is_error") is not True or not isinstance(result.get("content"), str)
            or ("cache_control" in result and result["cache_control"] != {"type": "ephemeral"})):
        return False
    text = result["content"]
    if len(text.encode("utf-16-le")) // 2 > 9000:
        return False
    def unique_pairs(pairs):
        value = {}
        for key, item in pairs:
            if key in value:
                raise ValueError("duplicate preview key")
            value[key] = item
        return value
    try:
        receipt = json.loads(text, object_pairs_hook=unique_pairs)
    except (TypeError, ValueError):
        return False
    required = {"representation", "version", "nativeSuccess", "status", "truncated", "timedOut",
                "cancelled", "launched", "cleanupIncomplete", "workspaceChanged", "message",
                "outputPreview", "sourceReceiptUTF8Bytes", "sourceReceiptSHA256", "notice",
                "capabilityLimits"}
    if (not isinstance(receipt, dict) or not required <= set(receipt)
            or not set(receipt) <= required | {"exitCode", "terminationSignal"}
            or receipt["representation"] != "fusion.commandFailurePreview"
            or type(receipt["version"]) is not int or receipt["version"] != 1
            or receipt["nativeSuccess"] is not False or receipt["status"] != "outputLimit"
            or receipt["truncated"] is not True or receipt["timedOut"] is not False
            or receipt["cancelled"] is not False or receipt["launched"] is not True
            or receipt["cleanupIncomplete"] is not False or receipt["workspaceChanged"] is not False
            or receipt["capabilityLimits"] != OUTPUT_LIMIT_CAPABILITY_LIMITS
            or not isinstance(receipt["message"], str) or len(receipt["message"].encode()) > 4096
            or not isinstance(receipt["notice"], str)
            or receipt["notice"] != "Output preview only; omitted output has not been inspected. Full captured text is visible in Fusion while this is the latest command. No persistent artifact is created."
            or type(receipt["sourceReceiptUTF8Bytes"]) is not int
            or not 65536 < receipt["sourceReceiptUTF8Bytes"] <= 524288
            or not isinstance(receipt["sourceReceiptSHA256"], str)
            or len(receipt["sourceReceiptSHA256"]) != 64
            or any(char not in "0123456789abcdef" for char in receipt["sourceReceiptSHA256"])):
        return False
    if ("exitCode" in receipt and (type(receipt["exitCode"]) is not int
                                   or not 0 <= receipt["exitCode"] <= 255)):
        return False
    if ("terminationSignal" in receipt and (type(receipt["terminationSignal"]) is not int
                                            or not 1 <= receipt["terminationSignal"] <= 128)):
        return False
    if "exitCode" in receipt and "terminationSignal" in receipt:
        return False
    preview = receipt["outputPreview"]
    keys = {"prefix", "suffix", "capturedUTF8Bytes", "includedUTF8Bytes", "omittedUTF8Bytes",
            "capturedSHA256", "previewTruncated"}
    if (not isinstance(preview, dict) or set(preview) != keys
            or not isinstance(preview["prefix"], str) or not isinstance(preview["suffix"], str)
            or type(preview["capturedUTF8Bytes"]) is not int
            or type(preview["includedUTF8Bytes"]) is not int
            or type(preview["omittedUTF8Bytes"]) is not int
            or preview["previewTruncated"] is not True):
        return False
    prefix, suffix = preview["prefix"], preview["suffix"]
    included = len(prefix.encode()) + len(suffix.encode())
    captured = OUTPUT_LIMIT_CAPTURE.encode()
    return (bool(prefix) and bool(suffix) and OUTPUT_LIMIT_CAPTURE.startswith(prefix)
            and OUTPUT_LIMIT_CAPTURE.endswith(suffix) and included < len(captured)
            and preview["capturedUTF8Bytes"] == len(captured)
            and preview["includedUTF8Bytes"] == included
            and preview["omittedUTF8Bytes"] == len(captured) - included
            and preview["capturedSHA256"] == hashlib.sha256(captured).hexdigest())


def valid_command_results(body, number, declined, output_limit=False):
    messages = body.get("messages")
    if (not isinstance(messages, list) or not messages or not isinstance(messages[0], dict)
            or messages[0].get("role") != "user"):
        return False
    initial = messages[0].get("content")
    if isinstance(initial, list):
        if (len(initial) != 1 or not isinstance(initial[0], dict)
                or initial[0].get("type") != "text" or not isinstance(initial[0].get("text"), str)
                or not initial[0]["text"]):
            return False
    elif not isinstance(initial, str) or not initial:
        return False
    offset = 1
    if len(messages) > 1 and isinstance(messages[1], dict) and messages[1].get("role") == "system":
        if messages[1].get("content") != []:
            return False
        offset = 2
    arguments = (OUTPUT_LIMIT_COMMAND_ARGUMENTS if output_limit else
                 DECLINED_COMMAND_ARGUMENTS if declined else COMMAND_ARGUMENTS)
    if len(messages) != offset + 2 * (number - 1):
        return False
    for index in range(1, number):
        assistant, user = messages[offset + 2 * (index - 1):offset + 2 * index]
        if (not isinstance(assistant, dict) or assistant.get("role") != "assistant"
                or not isinstance(user, dict) or user.get("role") != "user"):
            return False
        uses, results = assistant.get("content"), user.get("content")
        if (not isinstance(uses, list) or len(uses) != 1 or not isinstance(uses[0], dict)
                or not isinstance(results, list) or len(results) != 1):
            return False
        use = uses[0]
        actual_arguments = use.get("input")
        expected_arguments = arguments[index - 1]
        if (use.get("type") != "tool_use" or use.get("id") != f"toolu_candidate_{index}"
                or use.get("name") != "mcp__fusion__runCommand"
                or not isinstance(actual_arguments, dict) or set(actual_arguments) != set(expected_arguments)
                or any(type(actual_arguments[key]) is not type(value) or actual_arguments[key] != value
                       for key, value in expected_arguments.items())
                or not (valid_output_limit_result(results[0]) if output_limit else
                        valid_command_result(results[0], index, declined))):
            return False
    return True


class Handler(http.server.BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(0.5)

    def log_message(self, *_args):
        pass

    def read_body(self, size):
        # A peer sending one byte per socket timeout must not hold the handler forever.
        deadline = time.monotonic() + (10 if MODE in TRANSFER_TEXTS else 2)
        chunks = []
        remaining = size
        while remaining:
            seconds = deadline - time.monotonic()
            if seconds <= 0:
                return None
            self.connection.settimeout(min(0.5, seconds))
            try:
                chunk = self.rfile.read1(min(remaining, 16 * 1024))
            except (socket.timeout, TimeoutError, OSError):
                return None
            if not chunk:
                return None
            chunks.append(chunk)
            remaining -= len(chunk)
        return b"".join(chunks)

    def do_POST(self):
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self.send_error(400)
            return
        transfer = MODE in TRANSFER_TEXTS
        if not 0 < size <= (8 * 1024 * 1024 if transfer else 128 * 1024):
            self.send_error(413)
            return
        raw = self.read_body(size)
        if raw is None:
            self.send_error(408)
            return
        try:
            body = json.loads(raw)
        except ValueError:
            self.send_error(400)
            return
        if MODE.startswith("workspace-") and not isinstance(body, dict):
            self.send_error(400)
            return
        with requests_lock:
            expanded = MODE in ("workspace-mutations", "workspace-commands", "workspace-command-decline")
            request_limit = 8 if transfer else (28 if MODE == "workspace-full-budget" else (12 if expanded else (8 if MODE == "workspace-all-reads" else 4)))
            cumulative_limit = 24 * 1024 * 1024 if transfer else (2 * 1024 * 1024 if MODE == "workspace-full-budget" else (256 * 1024 if expanded else 128 * 1024))
            if len(requests) >= request_limit:
                refusal = 429
            elif size > cumulative_limit - sum(item["bytes"] for item in requests):
                refusal = 413
            else:
                refusal = None
                record = {"path": self.path, "bytes": size, "file": f"http-{len(requests)}.json"}
                if MODE not in ("workspace", "workspace-model-effort", "workspace-all-reads", "workspace-mutations",
                                "workspace-commands", "workspace-command-decline",
                                "workspace-command-output-limit", "workspace-full-budget",
                                "workspace-text-tool", "workspace-tool-text", "workspace-thinking",
                                "workspace-transfer-control", "workspace-transfer-unicode",
                                "workspace-redacted-thinking"):
                    record.update({"model": body.get("model"), "maxTokens": body.get("max_tokens"),
                                   "tools": body.get("tools"), "explicitEffortFields": explicit_effort_fields(body),
                                   "userText": text_input(body)})
                (ROOT / record["file"]).write_bytes(raw)
                requests.append(record)
                (ROOT / "requests.json").write_text(json.dumps(requests, separators=(",", ":")))
                number = sum(item["path"].split("?", 1)[0].endswith("/messages") for item in requests)
        if refusal is not None:
            self.send_error(refusal)
            return
        path = self.path.split("?", 1)[0]
        if path.endswith("/messages/count_tokens"):
            payload = b'{"input_tokens":1}'
            content_type = "application/json"
        elif path.endswith("/messages"):
            if MODE == "workspace":
                actual_tools = [item.get("name") for item in body.get("tools", [])]
                results = [block for message in body.get("messages", [])
                           for block in message.get("content", []) if isinstance(block, dict)
                           and block.get("type") == "tool_result"]
                if body.get("model") != MODEL or body.get("max_tokens") != 128 or sorted(actual_tools) != sorted(
                    f"mcp__fusion__{name}" for name in TOOLS
                ) or number > 2 or (number == 1 and results) or (number == 2 and not valid_native_read(results)):
                    self.send_error(422, "unexpected synthetic request")
                    return
                payload = response(number)
            elif MODE == "workspace-model-effort":
                actual_tools = body.get("tools")
                if (body.get("max_tokens") != 128 or not isinstance(actual_tools, list)
                        or len(actual_tools) != len(TOOLS)
                        or any(not isinstance(item, dict) or not isinstance(item.get("name"), str)
                               for item in actual_tools)
                        or sorted(item["name"] for item in actual_tools) != sorted(
                            f"mcp__fusion__{name}" for name in TOOLS)
                        or not valid_workspace_model_effort(body, number)):
                    self.send_error(422, "unexpected synthetic model/effort request")
                    return
                payload = response(number)
            elif MODE == "workspace-all-reads":
                actual_tools = body.get("tools")
                if (body.get("model") != MODEL or body.get("max_tokens") != 128
                        or not isinstance(actual_tools, list)
                        or any(not isinstance(item, dict) or not isinstance(item.get("name"), str)
                               for item in actual_tools)
                        or sorted(item["name"] for item in actual_tools) != sorted(
                            f"mcp__fusion__{name}" for name in TOOLS)
                        or len(actual_tools) != len(TOOLS) or not 1 <= number <= 5
                        or not valid_all_reads_results(body, number)):
                    self.send_error(422, "unexpected synthetic all-reads request")
                    return
                payload = all_reads_response(number)
            elif MODE == "workspace-full-budget":
                actual_tools = body.get("tools")
                if (body.get("model") != MODEL or body.get("max_tokens") != 128
                        or not isinstance(actual_tools, list)
                        or any(not isinstance(item, dict) or not isinstance(item.get("name"), str)
                               for item in actual_tools)
                        or len(actual_tools) != len(TOOLS)
                        or sorted(item["name"] for item in actual_tools) != sorted(
                            f"mcp__fusion__{name}" for name in TOOLS)
                        or not 1 <= number <= 25 or not valid_full_budget_results(body, number)):
                    self.send_error(422, "unexpected synthetic full-budget request")
                    return
                payload = all_reads_response(number, total=24, final_text="Twenty-four native reads completed.")
            elif transfer:
                actual_tools = body.get("tools")
                if (body.get("model") != MODEL or body.get("max_tokens") != 128
                        or not isinstance(actual_tools, list)
                        or len(actual_tools) != len(TOOLS)
                        or any(not isinstance(item, dict) or not isinstance(item.get("name"), str)
                               for item in actual_tools)
                        or sorted(item["name"] for item in actual_tools) != sorted(
                            f"mcp__fusion__{name}" for name in TOOLS)
                        or not valid_transfer_results(body, number, MODE)):
                    self.send_error(422, "unexpected synthetic transfer request")
                    return
                payload = all_reads_response(number, final_text="Four large native reads completed.",
                                             read_file_only=True)
            elif MODE in ("workspace-text-tool", "workspace-tool-text", "workspace-thinking",
                          "workspace-redacted-thinking"):
                actual_tools = body.get("tools")
                if (body.get("model") != MODEL or body.get("max_tokens") != 128
                        or not isinstance(actual_tools, list)
                        or any(not isinstance(item, dict) or not isinstance(item.get("name"), str)
                               for item in actual_tools)
                        or len(actual_tools) != len(TOOLS)
                        or sorted(item["name"] for item in actual_tools) != sorted(
                            f"mcp__fusion__{name}" for name in TOOLS)
                        or not valid_block_mode_request(body, number, MODE)):
                    self.send_error(422, "unexpected synthetic block request")
                    return
                payload = workspace_block_response(number, MODE)
            elif MODE == "workspace-mutations":
                actual_tools = body.get("tools")
                expected_tools = TOOLS + MUTATIONS
                if (body.get("model") != MODEL or body.get("max_tokens") != 128
                        or not isinstance(actual_tools, list)
                        or any(not isinstance(item, dict) or not isinstance(item.get("name"), str)
                               for item in actual_tools)
                        or len(actual_tools) != len(expected_tools)
                        or sorted(item["name"] for item in actual_tools) != sorted(
                            f"mcp__fusion__{name}" for name in expected_tools)
                        or not 1 <= number <= 6 or not valid_mutation_results(body, number)):
                    self.send_error(422, "unexpected synthetic mutation request")
                    return
                payload = mutations_response(number)
            elif MODE in ("workspace-commands", "workspace-command-decline",
                          "workspace-command-output-limit"):
                actual_tools = body.get("tools")
                expected_tools = TOOLS + MUTATIONS + ["runCommand"]
                declined = MODE == "workspace-command-decline"
                output_limit = MODE == "workspace-command-output-limit"
                step_count = 1 if declined or output_limit else len(COMMAND_ARGUMENTS)
                if (body.get("model") != MODEL or body.get("max_tokens") != 128
                        or not isinstance(actual_tools, list)
                        or any(not isinstance(item, dict) or not isinstance(item.get("name"), str)
                               for item in actual_tools)
                        or len(actual_tools) != len(expected_tools)
                        or sorted(item["name"] for item in actual_tools) != sorted(
                            f"mcp__fusion__{name}" for name in expected_tools)
                        or not 1 <= number <= step_count + 1
                        or not valid_command_results(body, number, declined, output_limit=output_limit)):
                    self.send_error(422, "unexpected synthetic command request")
                    return
                payload = commands_response(number, output_limit=output_limit)
            else:
                effort_fields = explicit_effort_fields(body)
                if (body.get("model") != EXPECTED_MODEL or body.get("max_tokens") != 128
                        or body.get("tools") not in (None, []) or text_input(body) != EXPECTED_PROMPT
                        or number != 1 or (EXPECTED_EFFORT is not None and
                                           (not effort_fields or any(value != EXPECTED_EFFORT
                                                                     for value in effort_fields.values())))):
                    self.send_error(422, "unexpected synthetic text request")
                    return
                if MODE == "text-stall":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    self.wfile.flush()
                    deadline = time.monotonic() + MAX_SECONDS
                    while time.monotonic() < deadline and not (ROOT / "stop-server").exists():
                        time.sleep(0.05)
                    return
                payload = text_response()
            content_type = "text/event-stream"
        else:
            self.send_error(404)
            return
        if len(payload) > 128 * 1024:
            self.send_error(500, "synthetic response limit")
            return
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def serve():
    class BoundedServer(http.server.ThreadingHTTPServer):
        daemon_threads = True

    server = BoundedServer(("127.0.0.1", 0), Handler)
    server.timeout = 0.1
    (ROOT / "server-mode.json").write_text(json.dumps({
        "mode": MODE, "expectedModel": EXPECTED_MODEL if MODE.startswith("text-") else MODEL,
        "expectedEffort": EXPECTED_EFFORT, "expectedPrompt": EXPECTED_PROMPT,
        "maxSeconds": MAX_SECONDS,
    }, separators=(",", ":")))
    (ROOT / "port.pending").write_text(str(server.server_port))
    (ROOT / "port.pending").replace(ROOT / "port")
    # Independent of socket activity, the server process exits after this deadline.
    deadline = time.monotonic() + MAX_SECONDS
    while time.monotonic() < deadline and not (ROOT / "stop-server").exists():
        server.handle_request()
    server.server_close()


def self_test():
    with tempfile.TemporaryDirectory(prefix="claude-candidate-server-test-") as temporary:
        root = Path(temporary)
        process = subprocess.Popen([sys.executable, __file__, str(root), "--max-seconds", "5"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            until = time.monotonic() + 2
            while not (root / "port").exists() and time.monotonic() < until:
                time.sleep(0.01)
            assert (root / "port").exists(), "server startup"
            port = int((root / "port").read_text())
            # Incomplete headers must time out without blocking a second connection.
            incomplete = socket.create_connection(("127.0.0.1", port), timeout=1)
            incomplete.sendall(b"POST /v1/messages HTTP/1.1\r\nContent-Length: 10\r\n")
            stalled = socket.create_connection(("127.0.0.1", port), timeout=1)
            stalled.sendall(b"POST /v1/messages HTTP/1.1\r\nHost: localhost\r\nContent-Length: 20\r\n\r\na")
            stalled.settimeout(2)
            assert b"408" in stalled.recv(4096), "incomplete body timeout"
            # A body trickle faster than the socket timeout still has a 2s absolute limit.
            trickle = socket.create_connection(("127.0.0.1", port), timeout=1)
            trickle.sendall(b"POST /v1/messages HTTP/1.1\r\nHost: localhost\r\nContent-Length: 20\r\n\r\na")
            start = time.monotonic()
            for _ in range(8):
                time.sleep(0.2)
                try:
                    trickle.sendall(b"a")
                except OSError:
                    break
            trickle.settimeout(2)
            answer = trickle.recv(4096)
            assert b"408" in answer and time.monotonic() - start < 3, "body deadline"
            incomplete.settimeout(1)
            assert incomplete.recv(4096) == b"", "incomplete header timeout"
            assert not (root / "requests.json").exists(), "partial request was recorded"
            incomplete.close()
            stalled.close()
            trickle.close()
            (root / "stop-server").write_text("")
            assert process.wait(timeout=2) == 0, "bounded server shutdown"
            print("candidate compatibility server partial-header/body self-test passed")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=2)
            process.stderr.close()


def self_test_text_input_shape():
    prompt = "Reply using the synthetic text fixture."
    user = {"role": "user", "content": [{"type": "text", "text": prompt,
                                           "cache_control": {"type": "ephemeral"}}]}
    body = {"output_config": {"effort": "medium"},
            "messages": [user, {"role": "system", "content": [],
                                "output_config": {"effort": "medium"}}]}
    assert text_input(body) == prompt, "observed empty effort metadata row"
    assert text_input({"messages": [{"role": "user", "content": prompt}]}) == prompt, "single user message"
    assert text_input({**body, "messages": body["messages"] + [user]}) is None, "extra history refused"
    assert text_input({**body, "messages": [user, {"role": "system", "content": [
        {"type": "text", "text": "hidden context"}], "output_config": {"effort": "medium"}}]}) is None, "nonempty system row refused"
    assert text_input({**body, "messages": [user, {"role": "system", "content": [],
        "output_config": {"effort": "high"}}]}) is None, "mismatched effort refused"
    assert text_input({**body, "output_config": {"effort": "ultra"},
                       "messages": [user, {"role": "system", "content": [],
                                           "output_config": {"effort": "ultra"}}]}) is None, "unsupported effort refused"
    assert text_input({**body, "messages": [user, {"role": "system", "content": [],
        "output_config": {"effort": "medium"}, "text": "extra"}]}) is None, "extra metadata refused"
    print("candidate compatibility server text input shape self-test passed")


def self_test_workspace_model_effort():
    initial = {"model": MODEL, "output_config": {"effort": "high"},
               "messages": [{"role": "user", "content": [{"type": "text", "text": "synthetic read"}]},
                            {"role": "system", "content": [], "output_config": {"effort": "high"}}]}
    assert valid_workspace_model_effort(initial, 1), "high effort initial request"
    metadata = {"path": "sample.txt", "byteCount": len(FIXTURE_TEXT.encode()),
                "sha256": hashlib.sha256(FIXTURE_TEXT.encode()).hexdigest()}
    continuation = copy.deepcopy(initial)
    continuation["messages"] += [
        {"role": "assistant", "content": [{"type": "tool_use", "id": "toolu_candidate_1",
                                            "name": "mcp__fusion__readFile", "input": {"path": "sample.txt"}}]},
        {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_candidate_1",
                                       "content": [{"type": "text", "text": json.dumps(metadata)},
                                                   {"type": "text", "text": FIXTURE_TEXT}]}]},
    ]
    assert valid_workspace_model_effort(continuation, 2), "high effort continuation"
    for change, label in [
        (lambda body: body.update(model="claude-sonnet-5-5"), "changed model"),
        (lambda body: body["output_config"].update(effort="medium"), "changed wire effort"),
        (lambda body: body["messages"][1]["output_config"].update(effort="medium"), "changed metadata effort"),
        (lambda body: body["messages"][1].update(content=[{"type": "text", "text": "private"}]), "nonempty metadata"),
        (lambda body: body["messages"][2]["content"][0].update(name="mcp__fusion__Bash"), "foreign tool"),
        (lambda body: body["messages"][3]["content"][0].update(tool_use_id="toolu_other"), "wrong result ID"),
        (lambda body: body["messages"][3]["content"][0]["content"][1].update(text="altered"), "altered read"),
    ]:
        altered = copy.deepcopy(continuation)
        change(altered)
        assert not valid_workspace_model_effort(altered, 2), f"{label} refused"
    print("candidate compatibility server workspace model/effort self-test passed")


def self_test_all_reads():
    def result(index):
        if index == 2:
            value = {"path": "sample.txt", "byteCount": len(FIXTURE_TEXT.encode()),
                     "sha256": hashlib.sha256(FIXTURE_TEXT.encode()).hexdigest()}
            content = [{"type": "text", "text": json.dumps(value)},
                       {"type": "text", "text": FIXTURE_TEXT}]
        else:
            content = [{"type": "text", "text": json.dumps(all_reads_result_value(index))}]
        return {"type": "tool_result", "tool_use_id": f"toolu_candidate_{index}", "content": content}

    for number in range(1, 6):
        prior = [result(index) for index in range(1, number)]
        body = {"messages": [{"role": "user", "content": prior}]}
        assert valid_all_reads_results(body, number), f"cumulative read results {number}"
        if prior:
            assert not valid_all_reads_results({"messages": [{"content": prior[:-1]}]}, number), "missing result refused"
            altered = json.loads(json.dumps(prior))
            altered[-1]["tool_use_id"] = "toolu_unexpected"
            assert not valid_all_reads_results({"messages": [{"content": altered}]}, number), "wrong ID refused"
            altered = json.loads(json.dumps(prior))
            altered[-1]["content"][0]["text"] = "{}"
            assert not valid_all_reads_results({"messages": [{"content": altered}]}, number), "altered result refused"
        assert not valid_all_reads_results({"messages": [{"content": prior + [result(1)]}]}, number), "extra result refused"
        stream = all_reads_response(number)
        frames = [json.loads(line[6:]) for line in stream.decode().splitlines() if line.startswith("data: ")]
        if number <= 4:
            assert frames[1]["content_block"]["name"] == f"mcp__fusion__{TOOLS[number - 1]}"
            assert json.loads(frames[2]["delta"]["partial_json"]) == ALL_READ_ARGUMENTS[number - 1]
        else:
            assert frames[2]["delta"]["text"] == "Four native reads completed."
        assert len(stream) <= 128 * 1024
    print("candidate compatibility server all-reads sequence self-test passed")


def self_test_workspace_new_modes():
    def result(index):
        read_index = (index - 1) % len(TOOLS) + 1
        if read_index == 2:
            value = {"path": "sample.txt", "byteCount": len(FIXTURE_TEXT.encode()),
                     "sha256": hashlib.sha256(FIXTURE_TEXT.encode()).hexdigest()}
            content = [{"type": "text", "text": json.dumps(value)},
                       {"type": "text", "text": FIXTURE_TEXT}]
        else:
            content = [{"type": "text", "text": json.dumps(all_reads_result_value(read_index))}]
        return {"type": "tool_result", "tool_use_id": f"toolu_candidate_{index}", "content": content}
    def pair(index):
        read_index = (index - 1) % len(TOOLS)
        use = {"type": "tool_use", "id": f"toolu_candidate_{index}",
               "name": f"mcp__fusion__{TOOLS[read_index]}", "input": ALL_READ_ARGUMENTS[read_index]}
        return [{"role": "assistant", "content": [use]}, {"role": "user", "content": [result(index)]}]
    initial = [{"role": "user", "content": [{"type": "text", "text": "synthetic reads",
                                               "cache_control": {"type": "ephemeral"}}]},
               {"role": "system", "content": [], "output_config": {"effort": "medium"}}]
    for number in range(1, 26):
        messages = json.loads(json.dumps(initial))
        for index in range(1, number):
            messages += pair(index)
        body = {"messages": messages}
        assert valid_full_budget_results(body, number), f"full read budget {number}"
        if number > 1:
            altered = json.loads(json.dumps(body))
            altered["messages"][-1]["content"][0]["tool_use_id"] = "toolu_other"
            assert not valid_full_budget_results(altered, number), "wrong read result ID refused"
            altered = json.loads(json.dumps(body))
            altered["messages"][-2]["content"][0]["name"] = "mcp__fusion__Bash"
            assert not valid_full_budget_results(altered, number), "foreign read tool refused"
            altered = json.loads(json.dumps(body))
            altered["messages"][-1]["content"][0]["content"][0]["text"] = "{}"
            assert not valid_full_budget_results(altered, number), "altered native read refused"
            assert not valid_full_budget_results({"messages": messages[:-1]}, number), "missing result refused"
        if number > 2:
            altered = json.loads(json.dumps(body))
            altered["messages"][-4:-2], altered["messages"][-2:] = altered["messages"][-2:], altered["messages"][-4:-2]
            assert not valid_full_budget_results(altered, number), "out-of-order reads refused"
        if number == 4:
            altered = json.loads(json.dumps(body))
            altered["messages"][-2]["content"][0]["input"]["startLine"] = True
            assert not valid_full_budget_results(altered, number), "boolean line number refused"
        stream = all_reads_response(number, total=24, final_text="Twenty-four native reads completed.")
        frames = [json.loads(line[6:]) for line in stream.decode().splitlines() if line.startswith("data: ")]
        if number <= 24:
            read_index = (number - 1) % len(TOOLS)
            assert frames[1]["content_block"]["name"] == f"mcp__fusion__{TOOLS[read_index]}"
            assert json.loads(frames[2]["delta"]["partial_json"]) == ALL_READ_ARGUMENTS[read_index]
        else:
            assert frames[2]["delta"]["text"] == "Twenty-four native reads completed."
        assert len(stream) <= 128 * 1024
    for mode, preamble in (("workspace-text-tool", "I will inspect the fixture. "),
                           ("workspace-tool-text", "The fixture tool call is ready. ")):
        assert valid_block_mode_request({"messages": initial}, 1, mode)
        text = {"type": "text", "text": preamble}
        use = {"type": "tool_use", "id": "toolu_candidate_1",
               "name": "mcp__fusion__listDirectory", "input": ALL_READ_ARGUMENTS[0]}
        blocks = [text, use]
        messages = initial + [{"role": "assistant", "content": blocks},
                              {"role": "user", "content": [result(1)]}]
        body = {"messages": messages}
        assert valid_block_mode_request(body, 2, mode), f"mixed continuation {mode}"
        altered = json.loads(json.dumps(body))
        altered["messages"][-2]["content"].reverse()
        assert not valid_block_mode_request(altered, 2, mode), "wrong mixed order refused"
        altered = json.loads(json.dumps(body))
        altered["messages"][-2]["content"][0]["text"] = "other"
        assert not valid_block_mode_request(altered, 2, mode), "altered mixed preamble refused"
        altered = json.loads(json.dumps(body))
        altered["messages"][-1]["content"][0]["content"][0]["text"] = "{}"
        assert not valid_block_mode_request(altered, 2, mode), "altered mixed read refused"
        first = workspace_block_response(1, mode)
        second = workspace_block_response(2, mode)
        frames = [json.loads(line[6:]) for line in first.decode().splitlines() if line.startswith("data: ")]
        starts = [frame["content_block"]["type"] for frame in frames if frame["type"] == "content_block_start"]
        assert starts == (["text", "tool_use"] if mode == "workspace-text-tool" else ["tool_use", "text"])
        assert b"Mixed block continuation completed." in second
        assert len(first) <= 128 * 1024 and len(second) <= 128 * 1024
    for mode, block_type, final in (("workspace-thinking", "thinking", "Thinking block completed."),
                                    ("workspace-redacted-thinking", "redacted_thinking",
                                     "Redacted thinking block completed.")):
        assert valid_block_mode_request({"messages": initial}, 1, mode)
        assert not valid_block_mode_request({"messages": initial + pair(1)}, 1, mode), "extra thinking history refused"
        altered = json.loads(json.dumps(initial))
        altered[1]["content"] = [{"type": "text", "text": "unexpected"}]
        assert not valid_block_mode_request({"messages": altered}, 1, mode), "nonempty system row refused"
        stream = workspace_block_response(1, mode)
        frames = [json.loads(line[6:]) for line in stream.decode().splitlines() if line.startswith("data: ")]
        starts = [frame["content_block"]["type"] for frame in frames if frame["type"] == "content_block_start"]
        assert starts == [block_type, "text"] and final.encode() in stream
        assert len(stream) <= 128 * 1024
    print("candidate compatibility server full-budget and block-mode self-tests passed")


def self_test_transfer_modes():
    initial = [{"role": "user", "content": [{"type": "text", "text": "synthetic transfer",
                                               "cache_control": {"type": "ephemeral"}}]},
               {"role": "system", "content": [], "output_config": {"effort": "medium"}}]
    for mode, text in TRANSFER_TEXTS.items():
        raw = text.encode("utf-8")
        assert len(raw) == 262144
        metadata = json.dumps({"path": "sample.txt", "byteCount": len(raw),
                               "sha256": hashlib.sha256(raw).hexdigest()},
                              separators=(",", ":"), sort_keys=True)
        def pair(index):
            use = {"type": "tool_use", "id": f"toolu_candidate_{index}",
                   "name": "mcp__fusion__readFile", "input": {"path": "sample.txt"}}
            result = {"type": "tool_result", "tool_use_id": f"toolu_candidate_{index}",
                      "content": [{"type": "text", "text": metadata}, {"type": "text", "text": text}],
                      "cache_control": {"type": "ephemeral"}}
            return [{"role": "assistant", "content": [use]},
                    {"role": "user", "content": [result]}]
        for number in range(1, 6):
            messages = copy.deepcopy(initial)
            for index in range(1, number):
                messages += pair(index)
            body = {"messages": messages}
            assert valid_transfer_results(body, number, mode), f"transfer sequence {mode} {number}"
            assert len(json.dumps(body).encode()) < 8 * 1024 * 1024, "transfer frame bound"
            stream = all_reads_response(number, final_text="Four large native reads completed.",
                                        read_file_only=True)
            frames = [json.loads(line[6:]) for line in stream.decode().splitlines() if line.startswith("data: ")]
            if number <= 4:
                assert frames[1]["content_block"]["id"] == f"toolu_candidate_{number}"
                assert frames[1]["content_block"]["name"] == "mcp__fusion__readFile"
                assert json.loads(frames[2]["delta"]["partial_json"]) == {"path": "sample.txt"}
            else:
                assert frames[2]["delta"]["text"] == "Four large native reads completed."
            assert len(stream) <= 128 * 1024
        complete = {"messages": messages}
        def refused(change, label):
            altered = copy.deepcopy(complete)
            change(altered["messages"])
            assert not valid_transfer_results(altered, 5, mode), label
        def reorder_last_pairs(rows):
            rows[-4:-2], rows[-2:] = rows[-2:], rows[-4:-2]
        refused(lambda rows: rows[-1]["content"][0]["content"][1].update(text=text[:-1]),
                "truncated text refused")
        refused(lambda rows: rows[-1]["content"][0]["content"][1].update(text="other" + text[5:]),
                "altered text refused")
        refused(lambda rows: rows[-1]["content"][0]["content"][0].update(text="{}"),
                "malformed metadata refused")
        refused(lambda rows: rows[-1]["content"][0]["content"][0].update(
            text=metadata[:-1] + ',"truncated":false}'), "unexpected truncation field refused")
        refused(lambda rows: rows[-1]["content"][0]["content"][0].update(
            text=metadata.replace('"byteCount":262144', '"byteCount":true')),
            "malformed byte count refused")
        refused(lambda rows: rows[-1]["content"][0]["content"][0].update(
            text=metadata[:-1] + ',"path":"sample.txt"}'), "duplicate metadata key refused")
        refused(lambda rows: rows[-2]["content"][0].update(name="mcp__fusion__Bash"),
                "foreign tool refused")
        refused(lambda rows: rows[-1]["content"][0].update(tool_use_id="toolu_candidate_1"),
                "duplicate result ID refused")
        refused(lambda rows: rows[-2]["content"][0]["input"].update(extra=True),
                "malformed arguments refused")
        refused(lambda rows: rows[-1]["content"][0].update(is_error=True),
                "error result refused")
        refused(lambda rows: rows[-1]["content"][0]["content"][1].update(extra="x"),
                "malformed content block refused")
        refused(reorder_last_pairs, "reordered read pair refused")
        assert not valid_transfer_results({"messages": messages[:-1]}, 5, mode), "missing result refused"
        assert not valid_transfer_results({"messages": messages + pair(1)}, 5, mode), "extra result refused"
    print("candidate compatibility server transfer-mode self-test passed")


def self_test_mutations():
    recovery = ".fusion-agent-recovery-00000000-0000-4000-8000-000000000001"
    def receipt(index):
        if index <= 3:
            value = (MUTATION_TEXT, REPLACEMENT_TEXT, EDITED_TEXT)[index - 1]
            return {"path": "a.txt", "byteCount": len(value.encode()),
                    "sha256": hashlib.sha256(value.encode()).hexdigest(),
                    "recoveryPath": recovery, "status": "written-and-verified"}
        identity = {"device": "16777231", "inode": "123", "kind": "directory" if index == 4 else "file",
                    "mode": 0o040700 if index == 4 else 0o100600, "owner": 501, "group": 20}
        if index == 4:
            return {"operation": "createDirectory", "path": "folder", "identity": identity,
                    "recoveryPath": recovery, "status": "verified"}
        return {"operation": "moveFile", "path": "a.txt", "destination": "folder/moved.txt",
                "byteCount": len(EDITED_TEXT.encode()),
                "sha256": hashlib.sha256(EDITED_TEXT.encode()).hexdigest(), "identity": identity,
                "recoveryPath": recovery, "status": "verified"}
    def pair(index):
        use = {"type": "tool_use", "id": f"toolu_candidate_{index}",
               "name": f"mcp__fusion__{MUTATIONS[index - 1]}", "input": MUTATION_ARGUMENTS[index - 1]}
        result = {"type": "tool_result", "tool_use_id": f"toolu_candidate_{index}",
                  "content": [{"type": "text", "text": json.dumps(receipt(index))}]}
        return [{"role": "assistant", "content": [use]}, {"role": "user", "content": [result]}]
    for number in range(1, 7):
        messages = [{"role": "user", "content": "synthetic mutation prompt"}]
        for index in range(1, number):
            messages += pair(index)
        body = {"messages": messages}
        assert valid_mutation_results(body, number), f"cumulative mutation results {number}"
        if number > 1:
            altered = json.loads(json.dumps(body))
            altered["messages"][-1]["content"][0]["tool_use_id"] = "toolu_other"
            assert not valid_mutation_results(altered, number), "wrong result ID refused"
            altered = json.loads(json.dumps(body))
            altered["messages"][-2]["content"][0]["input"] = {"path": "other.txt"}
            assert not valid_mutation_results(altered, number), "wrong mutation arguments refused"
            altered = json.loads(json.dumps(body))
            altered["messages"][-1]["content"][0]["is_error"] = True
            assert not valid_mutation_results(altered, number), "failed native tool refused"
            altered = json.loads(json.dumps(body))
            altered["messages"][-1]["content"][0]["content"][0]["text"] = "{}"
            assert not valid_mutation_results(altered, number), "unverified receipt refused"
        stream = mutations_response(number)
        frames = [json.loads(line[6:]) for line in stream.decode().splitlines() if line.startswith("data: ")]
        if number <= 5:
            assert frames[1]["content_block"]["name"] == f"mcp__fusion__{MUTATIONS[number - 1]}"
            assert json.loads(frames[2]["delta"]["partial_json"]) == MUTATION_ARGUMENTS[number - 1]
        else:
            assert frames[2]["delta"]["text"] == "Five native mutations verified."
        assert len(stream) <= 128 * 1024
    print("candidate compatibility server mutation sequence self-test passed")


def self_test_commands():
    def receipt(index):
        value = {"status": "completed" if index < 3 else "timedOut",
                 "output": (COMMAND_MARKER, "nonzero-output", "timeout-output")[index - 1],
                 "truncated": False, "timedOut": index == 3, "cancelled": False,
                 "launched": True, "cleanupIncomplete": False, "workspaceChanged": False,
                 "message": "synthetic command receipt",
                 "capabilityLimits": ["no network access", "no Docker or daemon socket access",
                                      "no persistent services or local-port exposure",
                                      "do not probe alternate hosts after a sandbox denial"]}
        if index < 3:
            value["exitCode"] = 0 if index == 1 else 7
        else:
            value["terminationSignal"] = 15
        return value
    def pair(index, declined):
        arguments = DECLINED_COMMAND_ARGUMENTS if declined else COMMAND_ARGUMENTS
        use = {"type": "tool_use", "id": f"toolu_candidate_{index}",
               "name": "mcp__fusion__runCommand", "input": arguments[index - 1]}
        if declined:
            result = {"type": "tool_result", "tool_use_id": f"toolu_candidate_{index}", "is_error": True,
                      "content": "The command was declined. No command was launched."}
        else:
            content = json.dumps(receipt(index))
            result = {"type": "tool_result", "tool_use_id": f"toolu_candidate_{index}",
                      "is_error": index != 1,
                      "content": [{"type": "text", "text": content}] if index == 1 else content}
        return [{"role": "assistant", "content": [use]}, {"role": "user", "content": [result]}]
    for declined in (False, True):
        steps = 1 if declined else 3
        for number in range(1, steps + 2):
            messages = [{"role": "user", "content": "synthetic command prompt"},
                        {"role": "system", "content": [], "output_config": {"effort": "medium"}}]
            for index in range(1, number):
                messages += pair(index, declined)
            body = {"messages": messages}
            assert valid_command_results(body, number, declined), f"cumulative command results {declined} {number}"
            if number > 1:
                altered = json.loads(json.dumps(body))
                altered["messages"][-1]["content"][0]["tool_use_id"] = "toolu_other"
                assert not valid_command_results(altered, number, declined), "wrong result ID refused"
                altered = json.loads(json.dumps(body))
                altered["messages"][-2]["content"][0]["input"]["command"] = "printf unexpected"
                assert not valid_command_results(altered, number, declined), "wrong command refused"
                for timeout in (True, float((DECLINED_COMMAND_ARGUMENTS if declined else COMMAND_ARGUMENTS)[number - 2]["timeoutSeconds"]),
                                (DECLINED_COMMAND_ARGUMENTS if declined else COMMAND_ARGUMENTS)[number - 2]["timeoutSeconds"] + 0.5):
                    altered = json.loads(json.dumps(body))
                    altered["messages"][-2]["content"][0]["input"]["timeoutSeconds"] = timeout
                    assert not valid_command_results(altered, number, declined), "non-integer timeout refused"
                altered = json.loads(json.dumps(body))
                altered["messages"][-2]["content"][0]["name"] = "mcp__fusion__Bash"
                assert not valid_command_results(altered, number, declined), "foreign tool refused"
                altered = json.loads(json.dumps(body))
                result = altered["messages"][-1]["content"][0]
                result["is_error"] = not result["is_error"]
                assert not valid_command_results(altered, number, declined), "wrong success/error flag refused"
                altered = json.loads(json.dumps(body))
                result = altered["messages"][-1]["content"][0]
                if declined:
                    result["content"] += " changed"
                elif number == 2:
                    result["content"][0]["text"] = "{}"
                else:
                    receipt_value = json.loads(result["content"])
                    receipt_value["cleanupIncomplete"] = True
                    result["content"] = json.dumps(receipt_value)
                assert not valid_command_results(altered, number, declined), "altered native result refused"
                if not declined:
                    for field, changed in (("truncated", True), ("cancelled", True),
                                           ("timedOut", number != 4),
                                           ("exitCode", True), ("exitCode", 5.0), ("exitCode", -1),
                                           ("exitCode", 256), ("exitCode", None),
                                           ("terminationSignal", True), ("terminationSignal", 15.0),
                                           ("terminationSignal", 0), ("terminationSignal", 15),
                                           ("terminationSignal", 16), ("terminationSignal", 129)):
                        if number == 4 and field == "terminationSignal" and type(changed) is int and changed == 15:
                            continue  # Exact observed timeout signal is the positive case.
                        altered = json.loads(json.dumps(body))
                        result = altered["messages"][-1]["content"][0]
                        raw = result["content"][0]["text"] if number == 2 else result["content"]
                        receipt_value = json.loads(raw)
                        receipt_value[field] = changed
                        if number == 2:
                            result["content"][0]["text"] = json.dumps(receipt_value)
                        else:
                            result["content"] = json.dumps(receipt_value)
                        assert not valid_command_results(altered, number, declined), f"contradictory {field} refused"
            stream = commands_response(number, declined=declined)
            frames = [json.loads(line[6:]) for line in stream.decode().splitlines() if line.startswith("data: ")]
            if number <= steps:
                assert frames[1]["content_block"]["name"] == "mcp__fusion__runCommand"
                expected = (DECLINED_COMMAND_ARGUMENTS if declined else COMMAND_ARGUMENTS)[number - 1]
                assert json.loads(frames[2]["delta"]["partial_json"]) == expected
            else:
                assert frames[2]["delta"]["text"] == (
                    "Command declined without execution." if declined else "Native commands verified.")
            assert len(stream) <= 128 * 1024
    print("candidate compatibility server command sequence self-test passed")


def self_test_command_output_limit():
    captured = OUTPUT_LIMIT_CAPTURE.encode()
    source = json.dumps({"status": "outputLimit", "output": OUTPUT_LIMIT_CAPTURE,
                         "truncated": True, "timedOut": False, "cancelled": False,
                         "launched": True, "cleanupIncomplete": False,
                         "workspaceChanged": False, "message": "synthetic output limit",
                         "capabilityLimits": OUTPUT_LIMIT_CAPABILITY_LIMITS}).encode()
    prefix, suffix = OUTPUT_LIMIT_CAPTURE[:100], OUTPUT_LIMIT_CAPTURE[-100:]
    preview = {
        "representation": "fusion.commandFailurePreview", "version": 1, "nativeSuccess": False,
        "status": "outputLimit", "truncated": True, "timedOut": False, "cancelled": False,
        "launched": True, "cleanupIncomplete": False, "workspaceChanged": False,
        "capabilityLimits": OUTPUT_LIMIT_CAPABILITY_LIMITS,
        "message": "synthetic output limit", "sourceReceiptUTF8Bytes": len(source),
        "sourceReceiptSHA256": hashlib.sha256(source).hexdigest(),
        "notice": "Output preview only; omitted output has not been inspected. Full captured text is visible in Fusion while this is the latest command. No persistent artifact is created.",
        "outputPreview": {"prefix": prefix, "suffix": suffix,
                          "capturedUTF8Bytes": len(captured),
                          "includedUTF8Bytes": len(prefix.encode()) + len(suffix.encode()),
                          "omittedUTF8Bytes": len(captured) - len(prefix.encode()) - len(suffix.encode()),
                          "capturedSHA256": hashlib.sha256(captured).hexdigest(),
                          "previewTruncated": True},
    }
    use = {"type": "tool_use", "id": "toolu_candidate_1", "name": "mcp__fusion__runCommand",
           "input": OUTPUT_LIMIT_COMMAND_ARGUMENTS[0]}
    result = {"type": "tool_result", "tool_use_id": "toolu_candidate_1",
              "is_error": True, "content": json.dumps(preview)}
    first = {"messages": [{"role": "user", "content": "synthetic output limit prompt"},
                          {"role": "system", "content": [], "output_config": {"effort": "medium"}}]}
    second = copy.deepcopy(first)
    second["messages"] += [{"role": "assistant", "content": [use]},
                           {"role": "user", "content": [result]}]
    assert valid_command_results(first, 1, False, output_limit=True)
    assert valid_command_results(second, 2, False, output_limit=True)
    for number in (1, 2):
        frames = [json.loads(line[6:]) for line in commands_response(number, output_limit=True).decode().splitlines()
                  if line.startswith("data: ")]
        if number == 1:
            assert frames[1]["content_block"]["id"] == "toolu_candidate_1"
            assert json.loads(frames[2]["delta"]["partial_json"]) == OUTPUT_LIMIT_COMMAND_ARGUMENTS[0]
        else:
            assert frames[2]["delta"]["text"] == "Command output limit verified."
    for field, changed in (("status", "completed"), ("truncated", False), ("timedOut", True),
                           ("cancelled", True), ("launched", False), ("cleanupIncomplete", True),
                           ("workspaceChanged", True), ("nativeSuccess", True),
                           ("sourceReceiptSHA256", "0" * 63), ("sourceReceiptUTF8Bytes", 65536)):
        altered = copy.deepcopy(second)
        altered_preview = copy.deepcopy(preview)
        altered_preview[field] = changed
        altered["messages"][-1]["content"][0]["content"] = json.dumps(altered_preview)
        assert not valid_command_results(altered, 2, False, output_limit=True), field
    for changed in (None, OUTPUT_LIMIT_CAPABILITY_LIMITS[:-1],
                    list(reversed(OUTPUT_LIMIT_CAPABILITY_LIMITS)),
                    ["no external network"] + OUTPUT_LIMIT_CAPABILITY_LIMITS[1:]):
        altered = copy.deepcopy(second)
        altered_preview = copy.deepcopy(preview)
        if changed is None:
            del altered_preview["capabilityLimits"]
        else:
            altered_preview["capabilityLimits"] = changed
        altered["messages"][-1]["content"][0]["content"] = json.dumps(altered_preview)
        assert not valid_command_results(altered, 2, False, output_limit=True), "native limits changed"
    for field, changed in (("capturedUTF8Bytes", 65535), ("includedUTF8Bytes", 199),
                           ("omittedUTF8Bytes", 0), ("capturedSHA256", "0" * 64),
                           ("prefix", "foreign"), ("suffix", "foreign"), ("previewTruncated", False)):
        altered = copy.deepcopy(second)
        altered_preview = copy.deepcopy(preview)
        altered_preview["outputPreview"][field] = changed
        altered["messages"][-1]["content"][0]["content"] = json.dumps(altered_preview)
        assert not valid_command_results(altered, 2, False, output_limit=True), field
    for field, changed in (("tool_use_id", "toolu_other"), ("is_error", False),
                           ("content", source.decode())):
        altered = copy.deepcopy(second)
        altered["messages"][-1]["content"][0][field] = changed
        assert not valid_command_results(altered, 2, False, output_limit=True), field
    altered = copy.deepcopy(second)
    altered["messages"][-2]["content"][0]["input"]["command"] = "printf foreign"
    assert not valid_command_results(altered, 2, False, output_limit=True)
    altered = copy.deepcopy(second)
    altered["messages"][-2]["content"][0]["id"] = "toolu_other"
    assert not valid_command_results(altered, 2, False, output_limit=True)
    altered = copy.deepcopy(second)
    altered_preview = copy.deepcopy(preview)
    altered_preview["output"] = OUTPUT_LIMIT_CAPTURE
    altered["messages"][-1]["content"][0]["content"] = json.dumps(altered_preview)
    assert not valid_command_results(altered, 2, False, output_limit=True), "full output cannot replace preview"
    print("candidate compatibility server command output-limit self-test passed")


def self_test_text_mode(mode):
    with tempfile.TemporaryDirectory(prefix="claude-candidate-text-server-test-") as temporary:
        root = Path(temporary)
        prompt = "Reply using the synthetic text fixture."
        command = [sys.executable, __file__, str(root), "--mode", mode,
                   "--expected-model", MODEL, "--expected-effort", "high",
                   "--expected-prompt", prompt, "--max-seconds", "5"]
        process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        connection = None
        try:
            until = time.monotonic() + 2
            while not (root / "port").exists() and time.monotonic() < until:
                time.sleep(0.01)
            assert (root / "port").exists(), f"{mode} server startup"
            connection = http.client.HTTPConnection("127.0.0.1", int((root / "port").read_text()), timeout=2)
            body = {"model": MODEL, "max_tokens": 128,
                    "messages": [{"role": "user", "content": [{"type": "text", "text": prompt,
                                                               "cache_control": {"type": "ephemeral"}}]},
                                 {"role": "system", "content": [], "output_config": {"effort": "high"}}],
                    "output_config": {"effort": "high"}}
            connection.request("POST", "/v1/messages", json.dumps(body).encode(),
                               {"Content-Type": "application/json"})
            result = connection.getresponse()
            assert result.status == 200, f"{mode} request validation"
            if mode == "text-success":
                stream = result.read()
                assert b"Candidate text stream completed." in stream and b"message_stop" in stream
            # In text-stall mode, leave the response body pending until owned shutdown.
            records = json.loads((root / "requests.json").read_text())
            assert len(records) == 1 and records[0]["tools"] is None
            assert records[0]["explicitEffortFields"] == {"output_config.effort": "high"}
            (root / "stop-server").write_text("")
            assert process.wait(timeout=2) == 0, f"{mode} bounded shutdown"
            print(f"candidate compatibility server {mode} self-test passed")
        finally:
            if connection is not None:
                connection.close()
            if process.poll() is None:
                process.kill()
                process.wait(timeout=2)
            process.stderr.close()


def main():
    global ROOT, MODE, EXPECTED_MODEL, EXPECTED_EFFORT, EXPECTED_PROMPT, MAX_SECONDS
    if sys.argv[1:] == ["--self-test-transfer"]:
        self_test_transfer_modes()
        return
    if sys.argv[1:] == ["--self-test-command-output-limit"]:
        self_test_command_output_limit()
        return
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        self_test_text_input_shape()
        self_test_workspace_model_effort()
        self_test_all_reads()
        self_test_workspace_new_modes()
        self_test_transfer_modes()
        self_test_mutations()
        self_test_commands()
        self_test_command_output_limit()
        self_test_text_mode("text-success")
        self_test_text_mode("text-stall")
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--mode", choices=["workspace", "workspace-model-effort", "workspace-all-reads", "workspace-full-budget",
                                           "workspace-transfer-control", "workspace-transfer-unicode",
                                           "workspace-text-tool", "workspace-tool-text", "workspace-thinking",
                                           "workspace-redacted-thinking", "workspace-mutations",
                                           "workspace-commands", "workspace-command-decline",
                                           "workspace-command-output-limit",
                                           "text-success", "text-stall"], default="workspace")
    parser.add_argument("--expected-model")
    parser.add_argument("--expected-effort")
    parser.add_argument("--expected-prompt")
    parser.add_argument("--max-seconds", type=float)
    args = parser.parse_args()
    if args.max_seconds is None:
        args.max_seconds = 75 if args.mode in TRANSFER_TEXTS else 35
    maximum_seconds = 75 if args.mode in TRANSFER_TEXTS else 35
    if not 0 < args.max_seconds <= maximum_seconds:
        parser.error(f"--max-seconds must be in (0, {maximum_seconds}]")
    if args.mode.startswith("text-") and not (args.expected_model and args.expected_prompt):
        parser.error("text modes require --expected-model and --expected-prompt")
    if args.mode.startswith("workspace") and any((args.expected_model, args.expected_effort, args.expected_prompt)):
        parser.error("workspace mode does not accept text expectations")
    ROOT = args.root
    MODE = args.mode
    EXPECTED_MODEL = args.expected_model
    EXPECTED_EFFORT = args.expected_effort
    EXPECTED_PROMPT = args.expected_prompt
    MAX_SECONDS = args.max_seconds
    serve()


if __name__ == "__main__":
    main()
