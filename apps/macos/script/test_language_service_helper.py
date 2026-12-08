#!/usr/bin/env python3
"""Real development helper journey in a disposable default-deny sandbox.

No vendor/model calls, app install, source writes, or production grant are used.
Pass the built helper executable as the only argument. Artifacts remain in /tmp.
"""
import hashlib
import json
import os
from pathlib import Path
import selectors
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: test_language_service_helper.py BUILT_HELPER")
    root = Path(tempfile.mkdtemp(prefix="fusion-sourcekit-session-", dir="/private/tmp"))
    print(str(root), flush=True)
    helper = root / "helper"
    shutil.copy2(Path(sys.argv[1]).resolve(strict=True), helper)
    for name in ("workspace", "cache", "home", "tmp"):
        (root / name).mkdir()
    original = 'let greeting = "👋"; let impossible: Int = "wrong"\n'
    source = root / "workspace" / "Diagnostics.swift"
    source.write_text(original)
    (root / "outside.swift").write_text("// Synthetic outside-project sentinel\n")
    (root / "workspace/Escape.swift").symlink_to(root / "outside.swift")
    (root / "workspace/Dangling.swift").symlink_to(root / "not-created.swift")
    # Same default-deny policy as the earlier direct SourceKit feasibility proof,
    # bound to this exact executable and fresh private workspace/cache.
    profile = f'''(version 1)
(deny default)
(allow process-exec (literal "{helper}"))
(deny process-exec (file-mode #o4000) (file-mode #o2000))
(allow file-read-metadata)
(allow file-read* (literal "/") (subpath "{root}")
 (subpath "/usr/lib") (subpath "/usr/share") (subpath "/System/Library")
 (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes")
 (subpath "/Library/Apple") (subpath "/Library/Developer/CommandLineTools"))
(allow file-map-executable (literal "{helper}") (subpath "/usr/lib")
 (subpath "/System/Library") (subpath "/System/Cryptexes")
 (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/Library/Apple")
 (subpath "/Library/Developer/CommandLineTools"))
(allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
(allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
(allow file-read-data file-write-data (subpath "/dev/fd"))
(allow file-write* (subpath "{root / 'cache'}"))
(allow sysctl-read)
(deny network*)
(deny syscall-unix (syscall-number 82 147 244))
'''
    policy = root / "helper.sb"
    policy.write_text(profile)
    toolchain = Path("/Library/Developer/CommandLineTools")
    library = toolchain / "usr/lib/sourcekitdInProc.framework/Versions/A/sourcekitdInProc"
    command = ["/usr/bin/sandbox-exec", "-f", str(policy), str(helper), "--development-fixture",
               str(library), str(root / "workspace"), str(toolchain / "SDKs/MacOSX.sdk"),
               str(toolchain / "usr/lib/swift"), str(root / "cache")]
    env = {"HOME": str(root / "home"), "CFFIXED_USER_HOME": str(root / "home"),
           "TMPDIR": str(root / "tmp"), "PATH": "/usr/bin:/bin", "LANG": "C"}
    started = time.monotonic()
    process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, env=env, start_new_session=True)
    selection = selectors.DefaultSelector()
    for stream, name in ((process.stdout, "stdout"), (process.stderr, "stderr")):
        os.set_blocking(stream.fileno(), False)
        selection.register(stream, selectors.EVENT_READ, name)
    out, err = bytearray(), bytearray()
    replies = []
    generation, document = str(uuid.uuid4()), str(uuid.uuid4())
    counter = 0

    def rpc(method, **fields):
        nonlocal counter
        counter += 1
        request = dict(version=1, generation=generation, id=counter, method=method, **fields)
        payload = json.dumps(request, ensure_ascii=False).encode()
        assert len(payload) < 4096
        process.stdin.write(len(payload).to_bytes(4, "big") + payload)
        process.stdin.flush()
        while time.monotonic() - started < 60:
            if len(out) >= 4:
                length = int.from_bytes(out[:4], "big")
                assert 0 < length <= 1024 * 1024, "Unexpected reply size"
                if len(out) >= length + 4:
                    reply = json.loads(out[4:length + 4])
                    del out[:length + 4]
                    assert reply["id"] == counter and reply["generation"].lower() == generation.lower()
                    assert reply["version"] == 1
                    replies.append(reply)
                    return reply
            events = selection.select(0.2)
            for key, _ in events:
                data = os.read(key.fileobj.fileno(), 65536)
                if not data:
                    selection.unregister(key.fileobj)
                    continue
                if key.data == "stdout":
                    out.extend(data)
                    assert len(out) <= 1024 * 1024 + 4
                else:
                    err.extend(data)
                    assert len(err) <= 32768
            if not selection.get_map() and not out:
                raise AssertionError("Helper exited before reply: " + err.decode(errors="replace"))
        raise TimeoutError("Original 60-second helper journey deadline expired")

    summary = {"fixture": str(root), "pid": process.pid, "helperSHA256": hashlib.sha256(helper.read_bytes()).hexdigest(),
               "librarySHA256": hashlib.sha256(library.read_bytes()).hexdigest(), "passed": False}
    try:
        assert rpc("initialize")["status"] == "ok"
        assert rpc("open", documentID=document, revision=1, relativePath="Diagnostics.swift", text=original)["status"] == "ok"
        before = rpc("diagnostics", documentID=document, revision=1)
        assert before["status"] == "ok" and before["diagnostics"]
        assert any(d["severity"] == "error" and d["offset"] == 45 and d["length"] == 7 for d in before["diagnostics"])
        fixed = 'let greeting = "👋"; let impossible: Int = 42\n'
        assert rpc("change", documentID=document, revision=2, text=fixed)["status"] == "ok"
        after = rpc("diagnostics", documentID=document, revision=2)
        assert after["status"] == "ok" and after["diagnostics"] == [] and not after["truncated"]
        completion_source = '"Hello 👋".\n'
        assert rpc("change", documentID=document, revision=3, text=completion_source)["status"] == "ok"
        complete = rpc("completion", documentID=document, revision=3, offset=13)
        assert complete["status"] == "ok" and complete["completions"]
        assert any(c["label"] == "count" for c in complete["completions"])
        assert all("<#" not in c["insertText"] and "#>" not in c["insertText"] for c in complete["completions"])
        stale = rpc("diagnostics", documentID=document, revision=2)
        assert stale["status"] == "error" and stale["error"] == "invalidState"
        interior = rpc("completion", documentID=document, revision=3, offset=8)
        assert interior["status"] == "error" and interior["error"] == "invalidRequest"
        cancel = rpc("cancel", targetID=7)
        assert cancel["status"] == "error" and cancel["error"] == "unsupportedCancellation"

        prefix = "fusionGre"
        prefix_source = (
            "func fusionGreet(name:String,count:Int)->String {\n"
            "    String(repeating:name,count:count)\n"
            "}\n"
            'let marker = "👋"; let greeting = fusionGre\n'
        )
        prefix_bytes = prefix_source.encode()
        prefix_start = prefix_bytes.rindex(prefix.encode())
        prefix_end = prefix_start + len(prefix.encode())
        assert prefix_start > prefix_source.rindex(prefix), "Emoji must make the UTF-8 byte offset differ"
        assert prefix_bytes[prefix_start:prefix_end] == prefix.encode()
        assert rpc("change", documentID=document, revision=4, text=prefix_source)["status"] == "ok"
        prefixed = rpc("completion", documentID=document, revision=4, offset=prefix_end)
        assert prefixed["status"] == "ok" and prefixed["completions"]
        assert isinstance(prefixed["truncated"], bool)
        insertion = "fusionGreet(name: value, count: value)"
        matches = [item for item in prefixed["completions"] if item["insertText"] == insertion]
        assert len(matches) == 1
        match = matches[0]
        assert match["replaceOffset"] == prefix_start
        assert match["replaceLength"] == len(prefix.encode())
        assert match["replaceOffset"] + match["replaceLength"] == prefix_end
        insertion_bytes = insertion.encode()
        first_placeholder = insertion_bytes.index(b"value")
        second_placeholder = insertion_bytes.index(b"value", first_placeholder + 1)
        assert match["placeholders"] == [
            {"offset": first_placeholder, "length": len(b"value")},
            {"offset": second_placeholder, "length": len(b"value")},
        ]
        completed_bytes = (prefix_bytes[:match["replaceOffset"]] + insertion_bytes
                           + prefix_bytes[match["replaceOffset"] + match["replaceLength"]:])
        assert completed_bytes.decode() == prefix_source[:prefix_source.rindex(prefix)] + insertion + "\n"
        assert "<#" not in insertion and "#>" not in insertion

        midword_source = prefix_source[:-1] + "Suffix\n"
        assert rpc("change", documentID=document, revision=5, text=midword_source)["status"] == "ok"
        midword = rpc("completion", documentID=document, revision=5, offset=prefix_end)
        assert midword["status"] == "ok" and midword["completions"] == [] and not midword["truncated"]
        assert rpc("close", documentID=document, revision=5)["status"] == "ok"
        new_document = str(uuid.uuid4())
        new_text = 'let path = "/example"\nlet escaped = "line\\nnext"\n'
        assert rpc("open", documentID=new_document, revision=1, relativePath="New.swift", text=new_text)["status"] == "ok"
        new_diagnostics = rpc("diagnostics", documentID=new_document, revision=1)
        assert new_diagnostics["status"] == "ok" and new_diagnostics["diagnostics"] == []
        assert not new_diagnostics["truncated"]
        assert rpc("close", documentID=new_document, revision=1)["status"] == "ok"
        for relative in ["Escape.swift", "Dangling.swift"]:
            escaped = rpc("open", documentID=str(uuid.uuid4()), revision=1, relativePath=relative, text="let value = 1\n")
            assert escaped["status"] == "error" and escaped["error"] == "invalidRequest"
        assert not (root / "workspace/New.swift").exists()
        assert (root / "outside.swift").read_text() == "// Synthetic outside-project sentinel\n"
        assert not (root / "not-created.swift").exists()
        assert rpc("shutdown")["status"] == "ok"
        process.stdin.close()
        process.wait(timeout=5)
        for key, _ in selection.select(0):
            data = os.read(key.fileobj.fileno(), 65536)
            if key.data == "stderr": err.extend(data)
            else: out.extend(data)
        assert process.returncode == 0 and not out and not err
        assert source.read_bytes() == original.encode()
        summary.update(passed=True, replyCount=len(replies), diagnosticCountBefore=len(before["diagnostics"]),
                       diagnosticCountAfter=len(after["diagnostics"]), completionCount=len(complete["completions"]),
                       typedPrefixCompletionCount=len(prefixed["completions"]),
                       typedPrefixTruncated=prefixed["truncated"],
                       typedPrefixReplacement=[match["replaceOffset"], match["replaceLength"]],
                       typedPrefixPlaceholders=len(match["placeholders"]), midwordCompletionRejected=True,
                       diskSourceUnchanged=True, newUnsavedFilePassed=True, outsideAndDanglingSymlinksRejected=True)
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try: process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=3)
        summary.update(exitCode=process.returncode, elapsedSeconds=round(time.monotonic() - started, 3))
        (root / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
        (root / "replies.json").write_text(json.dumps(replies, indent=2, ensure_ascii=False) + "\n")
        (root / "stderr.log").write_bytes(err)
        selection.close()
        print(json.dumps(summary), flush=True)


if __name__ == "__main__":
    main()
