#!/usr/bin/env python3
"""Disposable framed-byte peer for native language-service transport tests."""

import os
import signal
import sys


MAXIMUM_PAYLOAD_BYTES = 16 * 1024 * 1024
SPLIT_PAYLOAD = b"split-peer"
TRUNCATED_DECLARED_LENGTH = 8
TRUNCATED_BODY = b"cut"
FLOOD_STDERR_BYTES = 64 * 1024
BUDGET_FIRST_PAYLOAD = b"A" * 1024
BUDGET_SECOND_PAYLOAD = b"1234"
BUDGET_OVERFLOW_PAYLOAD = b"5"
MODES = {
    "echo",
    "split",
    "close-stdin-stay-alive",
    "close-outputs-stay-alive",
    "stall",
    "flood-stderr",
    "truncated",
    "budget-exact",
    "budget-overflow",
    "ignore-term",
}


def frame(payload):
    if not payload or len(payload) > MAXIMUM_PAYLOAD_BYTES:
        raise ValueError("invalid payload")
    return len(payload).to_bytes(4, byteorder="big") + payload


def read_exact(stream, count):
    chunks = bytearray()
    while len(chunks) < count:
        chunk = stream.read(count - len(chunks))
        if not chunk:
            return None if not chunks else bytes(chunks)
        chunks.extend(chunk)
    return bytes(chunks)


def echo():
    source = sys.stdin.buffer
    destination = sys.stdout.buffer
    while True:
        header = read_exact(source, 4)
        if header is None:
            return 0
        if len(header) != 4:
            return 2
        length = int.from_bytes(header, byteorder="big")
        if not 0 < length <= MAXIMUM_PAYLOAD_BYTES:
            return 2
        payload = read_exact(source, length)
        if payload is None or len(payload) != length:
            return 2
        destination.write(header)
        destination.write(payload)
        destination.flush()


def split():
    encoded = frame(SPLIT_PAYLOAD)
    destination = sys.stdout.buffer
    for chunk in (encoded[:1], encoded[1:3], encoded[3:4], encoded[4:6], encoded[6:]):
        destination.write(chunk)
        destination.flush()
    return 0


def wait_for_termination():
    while True:
        signal.pause()


def close_stdin_stay_alive():
    try:
        os.close(sys.stdin.fileno())
    except OSError:
        pass
    return wait_for_termination()


def close_outputs_stay_alive():
    for stream in (sys.stdout, sys.stderr):
        try:
            os.close(stream.fileno())
        except OSError:
            pass
    return wait_for_termination()


def flood_stderr():
    sys.stderr.buffer.write(b"E" * FLOOD_STDERR_BYTES)
    sys.stderr.buffer.flush()
    return wait_for_termination()


def emit_frames_and_wait(payloads):
    destination = sys.stdout.buffer
    for payload in payloads:
        destination.write(frame(payload))
        destination.flush()
    return wait_for_termination()


def main(arguments):
    if len(arguments) != 2 or arguments[1] not in MODES:
        return 64

    mode = arguments[1]
    if mode == "echo":
        return echo()
    if mode == "split":
        return split()
    if mode == "close-stdin-stay-alive":
        return close_stdin_stay_alive()
    if mode == "close-outputs-stay-alive":
        return close_outputs_stay_alive()
    if mode == "stall":
        return wait_for_termination()
    if mode == "ignore-term":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        return emit_frames_and_wait((b"ready",))
    if mode == "flood-stderr":
        return flood_stderr()
    if mode == "budget-exact":
        return emit_frames_and_wait((BUDGET_FIRST_PAYLOAD, BUDGET_SECOND_PAYLOAD))
    if mode == "budget-overflow":
        return emit_frames_and_wait((BUDGET_FIRST_PAYLOAD, BUDGET_SECOND_PAYLOAD, BUDGET_OVERFLOW_PAYLOAD))
    if mode == "truncated":
        sys.stdout.buffer.write(TRUNCATED_DECLARED_LENGTH.to_bytes(4, byteorder="big"))
        sys.stdout.buffer.write(TRUNCATED_BODY)
        sys.stdout.buffer.flush()
        return 0
    raise AssertionError("validated mode was not dispatched")


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
