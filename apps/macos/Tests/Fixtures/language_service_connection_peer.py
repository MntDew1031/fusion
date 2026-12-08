#!/usr/bin/env python3
"""Deterministic framed-JSON peer for language-service connection tests."""

import json
import signal
import sys
import time
import uuid


MAXIMUM_PAYLOAD_BYTES = 16 * 1024 * 1024
MODES = {"normal", "delayed", "duplicate", "wrong-revision", "stalled", "early-exit"}
DOCUMENT_METHODS = {"open", "change", "completion", "diagnostics", "close"}
METHODS = {"initialize", "shutdown", "open", "change", "completion", "diagnostics", "close", "cancel"}


def read_exact(stream, count):
    result = bytearray()
    while len(result) < count:
        chunk = stream.read(count - len(result))
        if not chunk:
            return None if not result else bytes(result)
        result.extend(chunk)
    return bytes(result)


def read_frame(stream):
    header = read_exact(stream, 4)
    if header is None:
        return None
    if len(header) != 4:
        raise ValueError("truncated header")
    length = int.from_bytes(header, byteorder="big")
    if not 0 < length <= MAXIMUM_PAYLOAD_BYTES:
        raise ValueError("invalid length")
    payload = read_exact(stream, length)
    if payload is None or len(payload) != length:
        raise ValueError("truncated payload")
    try:
        return json.loads(payload.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ValueError("invalid JSON") from error


def write_frame(stream, value):
    payload = json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if not 0 < len(payload) <= MAXIMUM_PAYLOAD_BYTES:
        raise ValueError("invalid response")
    stream.write(len(payload).to_bytes(4, byteorder="big"))
    stream.write(payload)
    stream.flush()


def valid_integer(value):
    return isinstance(value, int) and not isinstance(value, bool)


def valid_uuid(value):
    if not isinstance(value, str):
        return False
    try:
        uuid.UUID(value)
        return True
    except ValueError:
        return False


def expected_keys(method):
    common = {"version", "generation", "id", "method"}
    if method in {"initialize", "shutdown"}:
        return common
    if method == "open":
        return common | {"documentID", "revision", "relativePath", "text"}
    if method == "change":
        return common | {"documentID", "revision", "text"}
    if method == "completion":
        return common | {"documentID", "revision", "offset"}
    if method in {"diagnostics", "close"}:
        return common | {"documentID", "revision"}
    if method == "cancel":
        return common | {"targetID"}
    raise ValueError("unsupported method")


def validate_request(request):
    if not isinstance(request, dict):
        raise ValueError("request is not an object")
    method = request.get("method")
    if method not in METHODS or set(request) != expected_keys(method):
        raise ValueError("unsupported request")
    if request.get("version") != 1 or not valid_uuid(request.get("generation")):
        raise ValueError("invalid common request fields")
    if not valid_integer(request.get("id")) or request["id"] <= 0:
        raise ValueError("invalid request ID")
    if method in DOCUMENT_METHODS:
        if not valid_uuid(request.get("documentID")) or not valid_integer(request.get("revision")) or request["revision"] <= 0:
            raise ValueError("invalid document scope")
    if method == "open":
        if not isinstance(request["relativePath"], str) or not isinstance(request["text"], str):
            raise ValueError("invalid open request")
    if method == "change" and not isinstance(request["text"], str):
        raise ValueError("invalid change request")
    if method == "completion":
        if not valid_integer(request["offset"]) or request["offset"] < 0:
            raise ValueError("invalid completion offset")
    if method == "cancel":
        if not valid_integer(request["targetID"]) or not 0 < request["targetID"] < request["id"]:
            raise ValueError("invalid cancel request")


def reply_for(request):
    response = {
        "version": 1,
        "generation": request["generation"],
        "id": request["id"],
        "status": "ok",
    }
    if request["method"] in DOCUMENT_METHODS:
        response["documentID"] = request["documentID"]
        response["revision"] = request["revision"]
    if request["method"] == "completion":
        response["completions"] = [{
            "label": "value",
            "insertText": "value",
            "replaceOffset": request["offset"],
            "replaceLength": 0,
            "placeholders": [],
        }]
        response["truncated"] = False
    if request["method"] == "diagnostics":
        response["diagnostics"] = []
        response["truncated"] = False
    return response


def wait_for_termination():
    while True:
        signal.pause()


def serve(mode):
    source = sys.stdin.buffer
    destination = sys.stdout.buffer
    while True:
        request = read_frame(source)
        if request is None:
            return 0
        validate_request(request)
        method = request["method"]
        if method == "cancel":
            raise ValueError("unsupported request")
        if method == "completion" and mode == "stalled":
            return wait_for_termination()
        if method == "completion" and mode == "early-exit":
            return 0

        response = reply_for(request)
        if method == "completion" and mode == "delayed":
            time.sleep(0.15)
        if method == "completion" and mode == "wrong-revision":
            response["revision"] += 1
        write_frame(destination, response)
        if method == "completion" and mode == "duplicate":
            write_frame(destination, response)
        if method == "shutdown":
            return 0


def main(arguments):
    if len(arguments) != 2 or arguments[1] not in MODES:
        return 64
    try:
        return serve(arguments[1])
    except ValueError:
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
