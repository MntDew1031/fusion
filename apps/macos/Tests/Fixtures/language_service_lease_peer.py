#!/usr/bin/env python3
"""Lease-gated deterministic peer for language-service lifecycle tests."""

import importlib.util
from pathlib import Path
import sys


sys.dont_write_bytecode = True
EXPECTED_SENTINEL = b"authorized fixture\n"
MODES = {"normal", "stalled"}


def load_connection_peer():
    fixture = Path(__file__).resolve().parent / "language_service_connection_peer.py"
    specification = importlib.util.spec_from_file_location("language_service_connection_peer", fixture)
    if specification is None or specification.loader is None:
        raise RuntimeError("fixture unavailable")
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    return module


def sentinel_is_authorized():
    try:
        with open("sentinel.txt", "rb") as sentinel:
            return sentinel.read(len(EXPECTED_SENTINEL) + 1) == EXPECTED_SENTINEL
    except OSError:
        return False


def main(arguments):
    if len(arguments) != 2 or arguments[1] not in MODES:
        sys.stderr.write("invalid fixture invocation\n")
        return 64
    if not sentinel_is_authorized():
        sys.stderr.write("fixture authorization failed\n")
        return 2
    try:
        return load_connection_peer().serve(arguments[1])
    except (RuntimeError, ValueError):
        sys.stderr.write("fixture failed\n")
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
