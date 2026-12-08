#!/usr/bin/env python3
"""Run against the explicitly owned arm64 Docker fixture; never connects to a registry."""
import base64
import hashlib
import json
import os
import select
import struct
import subprocess
import sys
import time
import uuid


class Session:
    def __init__(self, container, executable="/fusion-remote-helper", mode=("--container",), root="/project/wire"):
        self.sequence = 0
        self.root = root
        self.child = subprocess.Popen(["docker", "exec", "-i", container, executable,
            *mode, "--root", root], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE)

    def __enter__(self):
        try:
            hello = self.call(1, {"version": 3})
            assert (hello["build"], hello["arch"], hello["root"]) == ("1.5.0", "arm64", self.root)
            assert hello["capabilities"] == ["list", "stat", "read", "write", "trash", "checkpoints",
                                              "transactions", "gitConflict"]
        except BaseException:
            self.__exit__(*sys.exc_info())
            raise
        return self

    def __exit__(self, kind, value, traceback):
        self.child.stdin.close()
        try:
            self.child.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.child.kill()
            self.child.wait(timeout=10)
            raise
        finally:
            self.child.stdout.close()
            self.child.stderr.close()
        if kind is None:
            assert self.child.returncode == 0

    def take(self, count):
        result = bytearray()
        deadline = time.monotonic() + 10
        while len(result) < count:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([self.child.stdout], [], [], remaining)[0], "reply timeout"
            chunk = os.read(self.child.stdout.fileno(), count - len(result))
            assert chunk, "helper exited early"
            result.extend(chunk)
        return result

    def call(self, opcode, request, status=0):
        self.sequence += 1
        body = struct.pack(">BI", opcode, self.sequence) + json.dumps(request).encode()
        self.child.stdin.write(struct.pack(">I", len(body)) + body)
        self.child.stdin.flush()
        length, = struct.unpack(">I", self.take(4))
        assert 5 <= length <= 65536
        body = self.take(length)
        code, sequence = struct.unpack(">BI", body[:5])
        assert (code, sequence) == (status, self.sequence), (opcode, code, status)
        return json.loads(body[5:])

    def read(self, path):
        result = self.call(4, {"path": path, "offset": 0})
        data = base64.b64decode(result["data"] or "", validate=True)
        assert len(data) == result["total"]
        assert hashlib.sha256(data).hexdigest() == result["sha256"]
        return data, result["revision"]

    def write(self, path, data):
        _, revision = self.read(path)
        operation = uuid.uuid4().hex
        self.call(5, {"path": path, "size": len(data), "sha256": hashlib.sha256(data).hexdigest(),
                      "expected": revision, "operationId": operation})
        self.call(6, {"offset": 0, "data": base64.b64encode(data).decode()})
        self.call(7, {})
        assert self.read(path)[0] == data
        return operation

    def rollback(self, operation):
        preview = self.call(16, {"id": operation})
        inverse = uuid.uuid4().hex
        self.call(18, {"id": operation, "operationId": inverse, "expectedBefore": preview["beforeRevision"]})
        return inverse


def journey(container, executable="/fusion-remote-helper", mode=("--container",)):
    with Session(container, executable, mode) as s:
        name = "synthetic-" + uuid.uuid4().hex + ".txt"
        s.call(2, {"path": ""})
        s.call(8, {"path": name, "kind": "file", "operationId": uuid.uuid4().hex})
        s.write(name, b"synthetic before\n")
        checkpoint = s.write(name, b"synthetic after\n")
        inverse = s.rollback(checkpoint)
        assert s.read(name)[0] == b"synthetic before\n"
        s.rollback(inverse)
        assert s.read(name)[0] == b"synthetic after\n"
        receipt = s.call(10, {"path": name, "operationId": uuid.uuid4().hex})
        s.call(4, {"path": name, "offset": 0}, status=3)
        s.call(12, {"id": receipt["recoveryId"], "operationId": uuid.uuid4().hex})
        assert s.read(name)[0] == b"synthetic after\n"
        for path, status in [("symlink", 2), ("hardlink", 2), ("../outside/secret", 1), ("nested-mount/secret", 2)]:
            s.call(4, {"path": path, "offset": 0}, status=status)
        s.call(8, {"path": "nested-mount/escape", "kind": "file", "operationId": uuid.uuid4().hex}, status=2)
    print("PASS full edit, Trash/restore, checkpoint rollback/Undo and root boundaries:", mode)


def refused(container, executable, arguments):
    result = subprocess.run(["docker", "exec", "-i", container, executable, *arguments],
                            input=b"", capture_output=True, timeout=10)
    assert result.returncode == 2 and not result.stdout, (arguments, result.returncode, result.stderr)


if __name__ == "__main__":
    container = sys.argv[1]
    assert container.startswith("fusion-62e-"), "only explicitly owned 62E fixtures"
    journey(container)
    ssh = "/project/.fusion-remote-helper/v1.5.0/arm64/fusion-remote-helper"
    journey(container, ssh, ())
    refused(container, "/fusion-remote-helper", ["--root", "/project/wire"])
    refused(container, ssh, ["--container", "--root", "/project/wire"])
    refused(container, "/project/copied-helper", ["--container", "--root", "/project/wire"])
    refused(container, "/fusion-remote-helper", ["--root", "/project/wire", "--container"])
    refused(container, "/fusion-remote-helper", ["--container", "--root", "/project/root-link"])
    refused(container, "/fusion-remote-helper", ["--container", "--root", "/project/wire/../outside"])
    print("PASS fixed container executable, unchanged SSH layout and rejected mixed flags/roots")
